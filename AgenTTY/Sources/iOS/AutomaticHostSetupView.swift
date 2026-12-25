import SwiftUI
import UIKit
import VisionKit

@safe
struct AutomaticHostSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AgenTTYSSHKeyStore.self) private var keyStore

    let analyticsClient: AgenTTYAnalyticsClient
    let trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    let onPairingCompleted: (HostsRoute) -> Void
    @State private var manualCode = ""
    @State private var showScanner = false
    @State private var errorMessage: String?
    @State private var pairingCodeExpired = false
    @State private var statusMessage: String?
    @State private var pairingTask: Task<Void, Never>?
    @State private var pairingTaskToken = 0
    @State private var pendingSetupState: AgenTTYAutomaticSetupPendingState?
    @State private var setupMode: AgenTTYAutomaticSetupMode = .recommended
    @State private var didRecordStartedAnalytics = false
    @State private var hostSetupFlowID = UUID().uuidString.lowercased()
    @FocusState private var focusedField: FormField?

    private enum FormField: Hashable {
        case code
    }

    private var hasPendingSetup: Bool {
        pendingSetupState != nil
    }

    private var canSubmitCode: Bool {
        AgenTTYPairingRelayClient.pairingCode(from: manualCode) != nil
            && pairingTask == nil
            && !hasPendingSetup
    }

    private var automaticSetupErrorIsPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    errorMessage = nil
                    pairingCodeExpired = false
                }
            }
        )
    }

    private var shouldHideSystemBackButton: Bool {
        pairingTask != nil || hasPendingSetup
    }

    var body: some View {
        List {
            Section {
                ForEach(AgenTTYAutomaticSetupMode.allCases, id: \.self) { mode in
                    automaticSetupModeRow(mode)
                }
            } header: {
                Text("Setup Mode")
            } footer: {
                Text("Both modes add one AgenTTY SSH public key for this user, use ~/.agentty for managed tmux/runtime files, and avoid editing normal shell startup files outside AgenTTY's managed directory.")
            }

            Section {
                HostCommandRow(
                    icon: "terminal",
                    title: "Run this on the host first",
                    command: setupMode.command
                )
                setupInfoRow(
                    icon: "network",
                    title: setupModeDetailTitle,
                    subtitle: setupModeDetailSubtitle
                )
            } header: {
                Text("Automatic Setup")
            } footer: {
                Text("Run the host command, then scan its QR code here. If scanning is inconvenient, you can type the short code manually.")
            }

            Section {
                Button {
                    openScanner()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.orange)
                            .frame(width: 18)

                        VStack(alignment: .leading, spacing: 3) {
                            Text("Scan Host QR")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(AppTheme.primaryText)

                            Text("Scan the QR code that the host command prints in the terminal.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }

                        Spacer(minLength: 4)

                        if pairingTask != nil {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "camera")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(AppTheme.secondaryText)
                        }
                    }
                    .padding(.vertical, 4)
                    .contentShape(.rect)
                }
                .disabled(pairingTask != nil || hasPendingSetup)
                .listRowBackground(AppTheme.sheetListRowBackground)

                SheetFormFieldRow(
                    icon: "number",
                    label: "Code",
                    placeholder: "ABCD-EFGH",
                    text: $manualCode,
                    field: .code,
                    focusedField: $focusedField,
                    isValid: canSubmitCode,
                    autocapitalization: .characters,
                    submitLabel: .go,
                    onSubmit: submitManualCode,
                    showsValidationIndicator: false,
                    trailingAccessory: AnyView(
                        Button("Pair") {
                            submitManualCode()
                        }
                        .disabled(!canSubmitCode)
                    )
                )
            } header: {
                Text("Claim Host")
            } footer: {
                if manualCode.unicodeScalars.count(where: { $0.isASCII && CharacterSet.alphanumerics.contains($0) }) > 8,
                   AgenTTYPairingRelayClient.pairingCode(from: manualCode) == nil {
                    Text("Enter the 8-character pairing code.")
                }
            }

            if let statusMessage {
                Section {
                    setupInfoRow(
                        icon: "hourglass",
                        title: "Status",
                        subtitle: statusMessage
                    )
                }
            }
        }
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Automatic Setup")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(shouldHideSystemBackButton)
        .onAppear {
            restorePendingStateIfNeeded()
            if !didRecordStartedAnalytics {
                didRecordStartedAnalytics = true
                record(setupEvent(.screenViewed))
            }
            resumePendingStateIfNeeded(reason: "view_appeared")
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            restorePendingStateIfNeeded()
            resumePendingStateIfNeeded(reason: "scene_active")
        }
        .onDisappear {
            cancelPairingTask()
        }
        .alert(
            pairingCodeExpired ? "Pairing Code Expired" : "Automatic Setup Error",
            isPresented: automaticSetupErrorIsPresented
        ) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "Unknown error.")
        }
        .toolbar {
            if shouldHideSystemBackButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        abandonAutomaticSetup()
                    }
                }
            }
        }
        .sheet(isPresented: $showScanner) {
            NavigationStack {
                PairingQRCodeScannerView(
                    onPayload: { payload in
                        showScanner = false
                        beginPairing(using: payload)
                    },
                    onError: { error in
                        showScanner = false
                        errorMessage = error.localizedDescription
                    }
                )
                .ignoresSafeArea()
                .navigationTitle("Scan Host QR")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            showScanner = false
                        }
                    }
                }
            }
            .presentationDetents([.large])
            .esmaTermSheetBackground()
        }
    }

    private func openScanner() {
        guard DataScannerViewController.isSupported else {
            errorMessage = PairingQRCodeScannerError.unsupported.localizedDescription
            return
        }
        guard DataScannerViewController.isAvailable else {
            errorMessage = PairingQRCodeScannerError.unavailable.localizedDescription
            return
        }
        record(setupEvent(.scannerOpened))
        showScanner = true
    }

    private func submitManualCode() {
        beginPairing(using: manualCode)
    }

    private func abandonAutomaticSetup() {
        clearPendingState()
        cancelPairingTask()
        errorMessage = nil
        statusMessage = nil
        dismiss()
    }

    private func cancelPairingTask() {
        pairingTaskToken &+= 1
        pairingTask?.cancel()
        pairingTask = nil
    }

    private func restorePendingStateIfNeeded() {
        guard let restored = AgenTTYAutomaticSetupPendingStateStore.load() else {
            pendingSetupState = nil
            if pairingTask == nil {
                statusMessage = nil
            }
            return
        }

        guard pendingSetupState != restored else { return }
        pendingSetupState = restored
        hostSetupFlowID = restored.flowID
        if pairingTask == nil {
            statusMessage = restored.statusMessage
        }
    }

    private func persistClaimedSession(
        sessionID: String,
        keyID: UUID,
        expiresAtEpochSeconds: Int
    ) {
        let claimedAtEpochSeconds = Int(Date().timeIntervalSince1970.rounded())
        AgenTTYAutomaticSetupPendingStateStore.saveClaimed(
            sessionID: sessionID,
            keyID: keyID,
            flowID: hostSetupFlowID,
            claimedAtEpochSeconds: claimedAtEpochSeconds,
            expiresAtEpochSeconds: expiresAtEpochSeconds
        )
        pendingSetupState = AgenTTYAutomaticSetupPendingStateStore.load()
    }

    private func clearPendingState() {
        pendingSetupState = nil
        AgenTTYAutomaticSetupPendingStateStore.clear()
    }

    private func resumePendingStateIfNeeded(reason: String) {
        guard pairingTask == nil, let pendingSetupState else { return }
        errorMessage = nil
        statusMessage = pendingSetupState.statusMessage
        switch pendingSetupState {
        case .claiming(let claim):
            launchPairingTask(
                failureContext: [
                    "resume_reason": reason,
                    "pending_state": "claiming",
                    "code_tail": String(claim.pairingCode.suffix(4)),
                ]
            ) {
                try await claimAndAwaitCompletion(
                    pairingCode: claim.pairingCode,
                    keyID: claim.keyID
                )
            }
        case .claimed(let session):
            launchPairingTask(
                failureContext: [
                    "resume_reason": reason,
                    "pending_state": "claimed",
                    "session_id": session.sessionID,
                ]
            ) {
                try await waitForCompletion(
                    sessionID: session.sessionID,
                    keyID: session.keyID
                )
            }
        }
    }

    private func launchPairingTask(
        failureContext: [String: String],
        operation: @escaping () async throws -> Void
    ) {
        cancelPairingTask()
        let taskToken = pairingTaskToken
        pairingTask = Task {
            defer {
                if pairingTaskToken == taskToken { pairingTask = nil }
            }

            do {
                try await operation()
            } catch {
                if isNonTerminalPairingInterruption(error) {
                    statusMessage = pendingSetupState?.statusMessage
                    return
                }

                var failureEvent = setupEvent(.failed)
                failureEvent.error = AgenTTYAnalyticsHostSetupErrorPayload(
                    category: .pairing,
                    message: error.localizedDescription
                )
                record(failureEvent)
                EsmaLog.notifications.error(
                    "event=pairing_flow_failure error=\(String(describing: error), privacy: .public)"
                )
                AgenTTYSentryService.capture(
                    error: error,
                    context: "automatic_host_setup",
                    data: failureContext
                )
                clearPendingState()
                statusMessage = nil
                pairingCodeExpired = (error as? AgenTTYPairingQRCodeSetupError) == .pairingExpired
                errorMessage = error.localizedDescription
            }
        }
    }

    private func isNonTerminalPairingInterruption(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }

        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    private func beginPairing(using rawCode: String) {
        guard let pairingCode = AgenTTYPairingRelayClient.pairingCode(from: rawCode) else {
            errorMessage = PairingQRCodeScannerError.unreadableCode.localizedDescription
            return
        }
        guard let keyID = keyStore.defaultGeneratedKeyID(named: defaultAutomaticKeyName) else {
            errorMessage = "Unable to create or load the default AgenTTY SSH key."
            return
        }

        cancelPairingTask()
        AgenTTYAutomaticSetupPendingStateStore.saveClaiming(
            pairingCode: pairingCode,
            keyID: keyID,
            flowID: hostSetupFlowID
        )
        pendingSetupState = AgenTTYAutomaticSetupPendingStateStore.load()
        errorMessage = nil
        statusMessage = pendingSetupState?.statusMessage
        record(setupEvent(.attemptStarted))
        record(setupEvent(.pairingClaimStarted))
        EsmaLog.notifications.notice(
            "event=pairing_flow_start code_tail=\(String(pairingCode.suffix(4)), privacy: .public) key_id=\(keyID.uuidString, privacy: .public)"
        )
        AgenTTYSentryService.addBreadcrumb(
            message: "Automatic host setup started",
            category: "pairing",
            level: "info",
            data: [
                "code_tail": String(pairingCode.suffix(4)),
                "key_id": keyID.uuidString,
            ]
        )
        launchPairingTask(
            failureContext: ["code_tail": String(pairingCode.suffix(4))]
        ) {
            try await claimAndAwaitCompletion(
                pairingCode: pairingCode,
                keyID: keyID
            )
        }
    }

    private func claimAndAwaitCompletion(
        pairingCode: String,
        keyID: UUID
    ) async throws {
        guard let authorizedKeyLine = keyStore.authorizedKeyLine(for: keyID) else {
            throw AgenTTYPairingQRCodeSetupError.missingSSHKey
        }

        let claim = try await AgenTTYPairingRelayClient.shared.claimPairingSession(
            code: pairingCode,
            publicKey: authorizedKeyLine
        )
        record(setupEvent(.pairingClaimed))
        EsmaLog.notifications.notice(
            "event=pairing_flow_claimed session_id=\(claim.sessionID, privacy: .public)"
        )
        AgenTTYSentryService.addBreadcrumb(
            message: "Automatic host setup claimed session",
            category: "pairing",
            level: "info",
            data: ["session_id": claim.sessionID]
        )
        manualCode = ""
        persistClaimedSession(
            sessionID: claim.sessionID,
            keyID: keyID,
            expiresAtEpochSeconds: claim.expiresAtEpochSeconds
        )
        statusMessage = "Waiting for the host to authorize the AgenTTY key..."
        try await waitForCompletion(sessionID: claim.sessionID, keyID: keyID)
    }

    private func waitForCompletion(sessionID: String, keyID: UUID) async throws {
        while !Task.isCancelled {
            let status = try await AgenTTYPairingRelayClient.shared.fetchPairingSessionStatus(sessionID: sessionID)

            switch status.status {
            case .pending, .claimed:
                try await Task.sleep(for: .seconds(1))
            case .completed:
                guard let completion = status.completion else {
                    throw AgenTTYPairingRelayError.invalidResponse
                }
                record(setupEvent(
                    .pairingCompleted,
                    completion: completion,
                    usesTailscaleAddress: completion.shouldUseTailscale
                ))
                EsmaLog.notifications.notice(
                    "event=pairing_completion_received session_id=\(sessionID, privacy: .public) username_present=\(completion.detectedUsername != nil) hostname_candidates=\(completion.hostnameCandidates.count)"
                )
                AgenTTYSentryService.addBreadcrumb(
                    message: "Pairing completion received",
                    category: "pairing",
                    level: "info",
                    data: [
                        "session_id": sessionID,
                        "username_present": completion.detectedUsername != nil ? "true" : "false",
                        "hostname_candidates": String(completion.hostnameCandidates.count),
                    ]
                )
                do {
                    statusMessage = "Verifying that this iPhone can open a usable terminal session..."
                    let nextRoute = try await nextRouteAfterPairingCompletion(
                        from: completion,
                        keyID: keyID
                    )
                    clearPendingState()
                    statusMessage = nil
                    presentNextStep(route: nextRoute)
                } catch {
                    EsmaLog.notifications.error(
                        "event=pairing_review_prep_failure session_id=\(sessionID, privacy: .public) error=\(String(describing: error), privacy: .public)"
                    )
                    AgenTTYSentryService.capture(
                        error: error,
                        context: "automatic_host_setup_review",
                        data: ["session_id": sessionID]
                    )
                    throw error
                }
                return
            case .failed:
                EsmaLog.notifications.error(
                    "event=pairing_completion_failed session_id=\(sessionID, privacy: .public) host_error=\(status.completion?.errorMessage ?? "none", privacy: .public)"
                )
                AgenTTYSentryService.addBreadcrumb(
                    message: "Pairing completion failed",
                    category: "pairing",
                    level: "error",
                    data: [
                        "session_id": sessionID,
                        "host_error": status.completion?.errorMessage ?? "none",
                    ]
                )
                throw AgenTTYPairingQRCodeSetupError.pairingFailed(
                    status.completion?.errorMessage ?? "The host failed to authorize the AgenTTY key."
                )
            case .expired:
                EsmaLog.notifications.error(
                    "event=pairing_completion_expired session_id=\(sessionID, privacy: .public)"
                )
                AgenTTYSentryService.addBreadcrumb(
                    message: "Pairing completion expired",
                    category: "pairing",
                    level: "error",
                    data: ["session_id": sessionID]
                )
                throw AgenTTYPairingQRCodeSetupError.pairingExpired
            }
        }
    }

    private func nextRouteAfterPairingCompletion(
        from completion: AgenTTYPairingSessionCompletionMetadata,
        keyID: UUID
    ) async throws -> HostsRoute {
        let candidates = AgenTTYPairingHostCandidateRanking.resolvedCandidates(from: completion)
        guard let firstCandidate = candidates.first else {
            throw AgenTTYPairingQRCodeSetupError.missingHostAddress
        }

        let username = completion.detectedUsername?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !username.isEmpty else {
            throw AgenTTYPairingQRCodeSetupError.missingDetectedUsername
        }

        if candidates.allSatisfy({ AgenTTYPairingHostCandidateRanking.isLowConfidence(kind: $0.kind) }) {
            let reviewDraft = try makeAutomaticDraft(
                from: completion,
                keyID: keyID,
                username: username,
                selectedCandidate: firstCandidate,
                allCandidates: candidates
            )
            return .addAutomaticReview(reviewDraft)
        }

        var startedEvent = setupEvent(.verificationStarted, completion: completion)
        startedEvent.verification = AgenTTYAnalyticsVerificationPayload(attemptCount: candidates.count)
        record(startedEvent)

        var firstFailure: (candidate: AgenTTYResolvedPairingHostCandidate, outcome: AgenTTYSSHTerminationOutcome)?
        for (index, candidate) in candidates.enumerated() {
            let candidateDraft = try makeAutomaticDraft(
                from: completion,
                keyID: keyID,
                username: username,
                selectedCandidate: candidate,
                allCandidates: candidates
            )
            guard let hostDraft = candidateDraft.makeHostDraft(authentication: .key(keyID)) else {
                continue
            }
            let verificationResult: AgenTTYHostConnectionVerificationResult
            do {
                verificationResult = try await verifyHostConnection(
                    hostDraft: hostDraft,
                    hostID: UUID(),
                    keyStore: keyStore,
                    trustedHostKeyStore: trustedHostKeyStore,
                    pinnedSSHHostPublicKeys: completion.sshHostPublicKeys
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                verificationResult = .failed(SSHClientSession.preflightFailureOutcome(for: error))
            }
            switch verificationResult {
            case .succeeded:
                var event = setupEvent(
                    .verificationSucceeded,
                    completion: completion,
                    usesTailscaleAddress: candidateDraft.isUsingSuggestedTailscaleAddress
                )
                event.verification = AgenTTYAnalyticsVerificationPayload(attemptCount: index + 1)
                record(event)
                return .addAutomaticReview(candidateDraft)
            case .failed(let outcome):
                if firstFailure == nil { firstFailure = (candidate, outcome) }
            }
        }

        let failedCandidate = firstFailure?.candidate ?? firstCandidate
        let fallbackDraft = try makeAutomaticDraft(
            from: completion,
            keyID: keyID,
            username: username,
            selectedCandidate: failedCandidate,
            allCandidates: candidates
        )

        let verificationFailureOutcome = firstFailure?.outcome ?? AgenTTYSSHTerminationOutcome(
            category: .other,
            failureStage: .tcpConnect,
            rawReason: "Automatic setup could not verify a usable connection.",
            wasReady: false,
            shouldReconnect: false
        )
        var troubleshootingDraft = fallbackDraft
        troubleshootingDraft.automaticVerificationFailureOutcome = verificationFailureOutcome
        var failureEvent = setupEvent(
            .verificationFailed,
            completion: completion,
            selectedCandidate: failedCandidate,
            usesTailscaleAddress: troubleshootingDraft.isUsingSuggestedTailscaleAddress
        )
        failureEvent.verification = AgenTTYAnalyticsVerificationPayload(
            attemptCount: candidates.count,
            failure: verificationFailureOutcome
        )
        failureEvent.error = AgenTTYAnalyticsHostSetupErrorPayload(
            category: .connectionVerification,
            message: verificationFailureOutcome.rawReason
        )
        record(failureEvent)
        failureEvent.reportFailureToSentry(context: "automatic_host_setup_verification_failed")
        return .addAutomaticTroubleshooting(troubleshootingDraft)
    }

    private func makeAutomaticDraft(
        from completion: AgenTTYPairingSessionCompletionMetadata,
        keyID: UUID,
        username: String,
        selectedCandidate: AgenTTYResolvedPairingHostCandidate,
        allCandidates: [AgenTTYResolvedPairingHostCandidate]
    ) throws -> HostFormDraft {
        guard let hostDraft = AgenTTYHostDraft(
            label: selectedCandidate.value,
            address: selectedCandidate.value,
            port: completion.port ?? AgenTTYConnection.defaultPort,
            username: username,
            authentication: .key(keyID)
        ) else {
            throw AgenTTYPairingQRCodeSetupError.invalidHostMetadata
        }

        var draft = HostFormDraft(defaultKeyID: keyID, setupMethod: .automaticReview)
        draft.label = hostDraft.label
        draft.address = hostDraft.address
        draft.portText = String(hostDraft.port)
        draft.username = hostDraft.username
        draft.suggestedTailscaleAddress = selectedCandidate.usesTailscale ? hostDraft.address : nil
        draft.passwordCredentialID = nil
        draft.pairingHostCandidates = allCandidates
        draft.automaticFlowID = hostSetupFlowID
        draft.detectedUsernameSource = completion.detectedUsernameSource
        draft.detectedUsernameSuspicious = completion.detectedUsernameSuspicious
        draft.automaticHostEnvironment = completion.analyticsHostEnvironment
        draft.automaticOriginalAddress = hostDraft.address
        draft.automaticOriginalPort = hostDraft.port
        draft.automaticOriginalUsername = hostDraft.username
        draft.pinnedSSHHostPublicKeys = completion.sshHostPublicKeys
        draft.connectionRoutePolicy = completion.relayCapable == true ? .directThenRelay : .directOnly
        draft.relayHostID = completion.relayCapable == true ? completion.relayHostID : nil
        return draft
    }

    private func setupEvent(
        _ stage: AgenTTYAnalyticsHostSetupStage,
        completion: AgenTTYPairingSessionCompletionMetadata? = nil,
        selectedCandidate: AgenTTYResolvedPairingHostCandidate? = nil,
        usesTailscaleAddress: Bool = false
    ) -> AgenTTYAnalyticsHostSetupFlowEvent {
        AgenTTYAnalyticsHostSetupFlowEvent(
            stage: stage,
            flowID: hostSetupFlowID,
            completion: completion,
            selectedCandidate: selectedCandidate,
            usesTailscaleAddress: usesTailscaleAddress
        )
    }

    private func record(_ event: AgenTTYAnalyticsHostSetupFlowEvent) {
        Task { await analyticsClient.recordHostSetupFlow(event) }
    }

    @MainActor
    private func presentNextStep(route: HostsRoute) {
        EsmaLog.notifications.notice(
            "event=pairing_review_ready route=\(String(describing: route), privacy: .public)"
        )
        AgenTTYSentryService.addBreadcrumb(
            message: "Pairing next step ready",
            category: "pairing",
            level: "info",
            data: [:]
        )
        record(setupEvent(.reviewPresented))
        onPairingCompleted(route)
    }

    private var defaultAutomaticKeyName: String {
        "AgenTTY on \(UIDevice.current.name)"
    }

    private var setupModeDetailTitle: String {
        switch setupMode {
        case .recommended:
            return "Recommended setup keeps SSH reliable"
        case .directOnly:
            return "Direct setup uses only reachable SSH"
        }
    }

    private var setupModeDetailSubtitle: String {
        switch setupMode {
        case .recommended:
            return "Full AgenTTY Setup adds a fallback relay connector when your iPhone cannot reach SSH directly. SSH remains normal SSH; the relay does not receive your private key or terminate the SSH session."
        case .directOnly:
            return "AgenTTY still handles the SSH key and managed runtime, but this host will only connect when your iPhone can reach SSH directly."
        }
    }

    private func automaticSetupModeRow(_ mode: AgenTTYAutomaticSetupMode) -> some View {
        Button {
            setupMode = mode
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: setupMode == mode ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(setupMode == mode ? .orange : AppTheme.secondaryText)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(mode.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.primaryText)

                        if let badge = mode.badge {
                            Text(badge)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }

                    Text(mode.summary)
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(pairingTask != nil || hasPendingSetup)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func setupInfoRow(icon: String, title: String, subtitle: String) -> some View {
        HostInfoRow(icon: icon, title: title, subtitle: subtitle, selectableSubtitle: true)
    }
}

@MainActor
func verifyHostConnection(
    hostDraft: AgenTTYHostDraft,
    hostID: UUID,
    keyStore: AgenTTYSSHKeyStore,
    trustedHostKeyStore: AgenTTYTrustedHostKeyStore,
    pinnedSSHHostPublicKeys: [String] = []
) async throws -> AgenTTYHostConnectionVerificationResult {
    guard case .key(let keyID) = hostDraft.authentication else {
        preconditionFailure("Host verification only supports key-based host drafts.")
    }

    let host = AgenTTYHost(
        id: hostID,
        label: hostDraft.label,
        address: hostDraft.address,
        usesTailscaleAddress: hostDraft.usesTailscaleAddress,
        port: hostDraft.port,
        username: hostDraft.username,
        authentication: hostDraft.authentication,
        connectionRoutePolicy: hostDraft.connectionRoutePolicy,
        relayHostID: hostDraft.relayHostID
    )
    var resolvedRoute: AgenTTYResolvedConnectionRoute?
    defer {
        resolvedRoute?.bridge?.close()
    }
    let route = try await AgenTTYConnectionRouteResolver.resolve(for: host)
    resolvedRoute = route
    let userAuthentication = try keyStore.userAuthentication(for: keyID, username: hostDraft.username)
    return try await AgenTTYHostConnectionVerifier.verify(
        connectionTarget: route.connectionTarget,
        userAuthentication: userAuthentication,
        trustedHostKeyStore: trustedHostKeyStore,
        acceptedOpenSSHPublicKeys: pinnedSSHHostPublicKeys,
        preShellProvisioner: { ssh in
            try await AgenTTYHostRuntimeProvisioner.prepareBaseRuntime(ssh: ssh)
        }
    )
}

private enum AgenTTYPairingQRCodeSetupError: LocalizedError, Equatable {
    case missingSSHKey
    case missingDetectedUsername
    case missingHostAddress
    case invalidHostMetadata
    case pairingFailed(String)
    case pairingExpired

    var errorDescription: String? {
        switch self {
        case .missingSSHKey:
            "Unable to load the selected AgenTTY SSH key."
        case .missingDetectedUsername:
            "Pairing completed, but the host did not report a usable username."
        case .missingHostAddress:
            "Pairing completed, but the host did not report a usable hostname."
        case .invalidHostMetadata:
            "Pairing completed with invalid host metadata."
        case .pairingFailed(let message):
            message
        case .pairingExpired:
            "Run Automatic Setup on the host again."
        }
    }
}
