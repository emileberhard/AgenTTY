import SwiftUI
import UIKit
import VisionKit

struct PendingHostSave {
    enum Target {
        case newHost
        case existing(AgenTTYHost)

        var existingHostID: UUID? {
            guard case .existing(let host) = self else { return nil }
            return host.id
        }
    }

    let hostDraft: AgenTTYHostDraft
    let target: Target
}

enum HostValidationFailure {
    case unreachable(AgenTTYHostReachabilityError)
    case unverified(AgenTTYSSHTerminationOutcome)

    var guidance: AgenTTYSSHRecoveryDescription {
        switch self {
        case .unreachable(let error):
            AgenTTYHostReachabilityGuidance.guidance(for: error)
        case .unverified(let outcome):
            AgenTTYSSHRecoveryGuidance.guidance(for: outcome)
        }
    }

    var alertTitle: String {
        switch self {
        case .unreachable:
            "Couldn't Reach Host"
        case .unverified:
            guidance.title
        }
    }

    var saveStage: AgenTTYAnalyticsHostSetupStage {
        switch self {
        case .unreachable:
            .saveSucceededUnreachable
        case .unverified:
            .saveSucceededUnverified
        }
    }
}

@safe
struct HostDetailView: View {
    @Environment(AgenTTYHostStore.self) private var hostStore
    @Environment(AgenTTYSSHKeyStore.self) private var keyStore
    @Environment(AgenTTYHostReachabilityMonitor.self) private var reachabilityMonitor
    @Environment(TerminalInputRouter.self) private var inputRouter

    let mode: HostDetailMode
    let onFinished: () -> Void
    let trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    let passwordStore: AgenTTYSSHPasswordStore
    let analyticsClient: AgenTTYAnalyticsClient

    @State private var draft: HostFormDraft
    @FocusState private var focusedField: FormField?
    @State private var showDeleteConfirmation = false
    @State private var showSSHKeyCreation = false
    @State private var trustedFingerprint: String?
    @State private var errorMessage: String?
    @State private var saveStep: SaveStep = .editing
    @State private var lastValidationFailure: HostValidationFailure?
    @State private var didRecordStartedAnalytics = false
    @State private var storedPasswordAvailable = false
    @State private var showReachabilityTroubleshooting = false
    @State private var localHostSetupFlowID = UUID().uuidString.lowercased()
    @State private var resolvedConnectionStatus: AgenTTYHostConnectionStatusResolution?

    private enum SaveStep {
        case editing
        case resolvingDuplicate(AgenTTYHostDraft, existing: AgenTTYHost)
        case validating(Task<Void, Never>)
        case validationFailed(PendingHostSave, HostValidationFailure)
    }

    private enum FormField: Hashable {
        case label
        case address
        case port
        case username
        case password
    }

    init(
        mode: HostDetailMode,
        onFinished: @escaping () -> Void,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore,
        passwordStore: AgenTTYSSHPasswordStore,
        analyticsClient: AgenTTYAnalyticsClient
    ) {
        self.mode = mode
        self.onFinished = onFinished
        self.trustedHostKeyStore = trustedHostKeyStore
        self.passwordStore = passwordStore
        self.analyticsClient = analyticsClient

        let initialDraft = switch mode {
        case .add(let draft): draft
        case .edit(let host): HostFormDraft(host: host)
        }
        _draft = State(initialValue: initialDraft)
    }

    private var availableKeys: [AgenTTYSSHKey] {
        keyStore.keysWithUsableMaterial
    }

    private var selectedKeyPickerSelection: Binding<HostKeyPickerSelection> {
        Binding(
            get: {
                if let selectedKeyID = draft.selectedKeyID,
                   availableKeys.contains(where: { $0.id == selectedKeyID }) {
                    return .existing(selectedKeyID)
                }

                guard let fallbackKeyID = availableKeys.first?.id else {
                    return .addNew
                }

                return .existing(fallbackKeyID)
            },
            set: { selection in
                switch selection {
                case .existing(let keyID):
                    draft.selectedKeyID = keyID
                case .addNew:
                    showSSHKeyCreation = true
                }
            }
        )
    }

    private var selectedAuthorizedKeyLine: String? {
        guard let selectedKeyID = draft.selectedKeyID else { return nil }
        return keyStore.authorizedKeyLine(for: selectedKeyID)
    }

    private var isFormValid: Bool {
        guard draft.isLabelValid,
              draft.isAddressValid,
              draft.isPortValid,
              draft.isUsernameValid,
              let selectedKeyID = draft.selectedKeyID,
              availableKeys.contains(where: { $0.id == selectedKeyID }) else {
            return false
        }

        switch draft.setupMethod {
        case .manual, .automaticReview:
            return true
        case .oneTimePassword:
            return !draft.normalizedPassword.isEmpty || storedPasswordAvailable
        }
    }

    private var isSaving: Bool {
        if case .validating = saveStep { return true }
        return false
    }

    private var trustedFingerprintText: String {
        trustedFingerprint ?? "not trusted yet"
    }

    private var trustedFingerprintStyle: Color {
        trustedFingerprint == nil ? AppTheme.secondaryText : .green
    }

    private var errorAlertIsPresented: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    errorMessage = nil
                }
            }
        )
    }

    private var failedValidation: (pendingSave: PendingHostSave, failure: HostValidationFailure)? {
        guard case .validationFailed(let pendingSave, let failure) = saveStep else { return nil }
        return (pendingSave, failure)
    }

    private var validationAlertIsPresented: Binding<Bool> {
        Binding(
            get: { failedValidation != nil },
            set: { isPresented in
                if !isPresented, failedValidation != nil { saveStep = .editing }
            }
        )
    }

    private var duplicateHost: (hostDraft: AgenTTYHostDraft, existingHost: AgenTTYHost)? {
        guard case .resolvingDuplicate(let hostDraft, let existingHost) = saveStep else { return nil }
        return (hostDraft, existingHost)
    }

    private var duplicateHostDialogIsPresented: Binding<Bool> {
        Binding(
            get: { duplicateHost != nil },
            set: { isPresented in
                if !isPresented, duplicateHost != nil { saveStep = .editing }
            }
        )
    }

    private var reachabilityIndicatorState: HostReachabilityIndicatorState {
        guard case .edit(let host) = mode else { return .checking }
        if host.id == hostStore.activeHostID, inputRouter.hostConnectionPhase == .connected {
            return .reachable
        }
        if let resolvedConnectionStatus {
            return resolvedConnectionStatus.isReachable ? .reachable : .unreachable
        }
        return HostReachabilityIndicatorState(tracker: reachabilityMonitor.trackersByHostID[host.id])
    }

    private var reachabilityFailureMessage: String? {
        if let resolvedConnectionStatus, !resolvedConnectionStatus.isReachable {
            return resolvedConnectionStatus.failureMessage
        }
        guard case .edit(let host) = mode else { return nil }
        return reachabilityMonitor.trackersByHostID[host.id]?.lastFailureMessage
    }

    private var connectionMethod: AgenTTYHostConnectionMethod? {
        guard case .edit = mode else { return nil }
        return resolvedConnectionStatus?.method
    }

    private var canRetryReachability: Bool {
        mode.existing != nil && reachabilityIndicatorState != .checking
    }

    private var shouldShowReachabilityActions: Bool {
        reachabilityIndicatorState == .unreachable
    }

    private var tailscaleReachabilityReminder: String {
        "If you chose Tailscale for this host, make sure Tailscale is installed and connected on this iPhone before saving."
    }

    private var hostAddressNormalizationNote: String? {
        guard !draft.address.isEmpty else { return nil }
        let normalizedAddress = draft.normalizedAddress
        guard !normalizedAddress.isEmpty, normalizedAddress != draft.address else { return nil }
        return "AgenTTY will save and verify this host as \(normalizedAddress)."
    }

    private var deleteHostConfirmationTitle: String {
        guard case .edit(let host) = mode else { return "Delete" }
        return "Delete \"\(host.label)\""
    }

    var body: some View {
        List {
            if case .edit = mode {
                reachabilityStatusSection
            }

            if draft.isUsingSuggestedTailscaleAddress {
                tailscaleSetupSection
            }

            if !automaticReviewWarnings.isEmpty {
                automaticReviewWarningsSection
            }

            switch draft.setupMethod {
            case .manual, .automaticReview:
                hostDetailsSection(includePasswordField: false)
                manualKeySection

                if let selectedAuthorizedKeyLine {
                    Section {
                        SSHPublicKeyExportView(publicKey: selectedAuthorizedKeyLine)
                    } header: {
                        Text("Public Key")
                    } footer: {
                        Text("Copy or share this public key and add it to ~/.ssh/authorized_keys on the host before saving.")
                    }
                }
            case .oneTimePassword:
                hostDetailsSection(includePasswordField: true)
                oneTimePasswordKeySection
            }

            if case .edit(let host) = mode {
                trustedHostKeySection(for: host)
                deleteHostSection
            }
        }
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .disabled(isSaving)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(mode.isAdd ? "New Host" : (draft.label.isEmpty ? "Edit Host" : draft.label))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("Save") { commitSave() }
                        .disabled(!isFormValid)
                }
            }
        }
        .onAppear {
            syncSelectedKeyIfNeeded()
            refreshTrustedFingerprint()
            refreshStoredPasswordAvailability()
            if case .edit(let host) = mode {
                reachabilityMonitor.setFocusedHostID(host.id)
            }
            guard draft.setupMethod != .automaticReview, !didRecordStartedAnalytics else { return }
            didRecordStartedAnalytics = true
            record(setupEvent(.screenViewed))
        }
        .onDisappear {
            if case .validating(let task) = saveStep {
                task.cancel()
                saveStep = .editing
            }
            if case .edit(let host) = mode {
                reachabilityMonitor.clearFocusedHost(ifMatches: host.id)
            }
        }
        .onChange(of: keyStore.usableKeyIDs) { _, _ in
            syncSelectedKeyIfNeeded()
        }
        .navigationDestination(isPresented: $showReachabilityTroubleshooting) {
            HostReachabilityTroubleshootingView(
                draft: draft,
                failureMessage: reachabilityFailureMessage,
                validationFailure: lastValidationFailure
            )
        }
        .confirmationDialog(
            "Possible Duplicate Host",
            isPresented: duplicateHostDialogIsPresented,
            titleVisibility: .visible,
            presenting: duplicateHost
        ) { duplicate in
            duplicateHostDialogActions(hostDraft: duplicate.hostDraft, existingHost: duplicate.existingHost)
        } message: { _ in
            Text("AgenTTY found an existing host that looks like the same machine. Replace it or keep both entries.")
        }
        .sheetDestructiveAlert(
            title: "Delete Host",
            confirmTitle: deleteHostConfirmationTitle,
            message: "This host will be removed. This cannot be undone.",
            isPresented: $showDeleteConfirmation,
            onConfirm: confirmDeleteHost
        )
        .alert(
            "Host Setup Error",
            isPresented: errorAlertIsPresented
        ) {
            Button("OK") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "Unknown error.")
        }
        .alert(
            lastValidationFailure?.alertTitle ?? "",
            isPresented: validationAlertIsPresented,
            presenting: failedValidation
        ) { validation in
            Button("Edit Host", role: .cancel) {}
            Button("Troubleshoot") {
                showReachabilityTroubleshooting = true
            }
            Button("Save Anyway", role: .destructive) {
                record(setupEvent(.saveAnywayTapped))
                finishSave(with: validation.pendingSave, overriding: validation.failure)
            }
        } message: { validation in
            Text(warningMessage(for: validation.failure))
        }
        .sheet(isPresented: $showSSHKeyCreation) {
            TerminalSSHKeysSheet(
                analyticsClient: analyticsClient,
                startsInAddMode: true,
                onAddKeyCreated: { newKeyID in
                    draft.selectedKeyID = newKeyID
                    showSSHKeyCreation = false
                }
            )
            .environment(keyStore)
            .environment(hostStore)
            .esmaTermSheetBackground()
        }
        .task(id: connectionMethodResolutionTaskID) {
            guard case .edit(let host) = mode else {
                resolvedConnectionStatus = nil
                return
            }
            resolvedConnectionStatus = await AgenTTYHostConnectionMethodResolver.resolveCurrentStatus(
                for: host,
                liveMethod: inputRouter.hostConnectionMethod,
                isActiveHostConnected: host.id == hostStore.activeHostID
                    && inputRouter.hostConnectionPhase == .connected
            )
        }
    }

    private var connectionMethodResolutionTaskID: String? {
        guard case .edit(let host) = mode else { return nil }
        var components = [
            host.id.uuidString.lowercased(),
            AgenTTYHostStore.normalizedAddress(host.address),
            host.connectionRoutePolicy.rawValue,
            host.relayHostID ?? "no-relay",
            host.usesTailscaleAddress ? "tailscale" : "direct",
        ]
        if host.id == hostStore.activeHostID {
            components.append(String(describing: inputRouter.hostConnectionPhase))
            components.append(inputRouter.hostConnectionMethod?.rawValue ?? "no-live-method")
        }
        return components.joined(separator: "|")
    }

    @ViewBuilder
    private func trustedHostKeySection(for host: AgenTTYHost) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "key.2.on.ring")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryText)
                    .frame(width: 18)

                Text("Trusted Host Key")
                    .foregroundStyle(AppTheme.primaryText)

                Spacer(minLength: 4)

                Text(trustedFingerprintText)
                    .font(.caption.monospaced())
                    .foregroundStyle(trustedFingerprintStyle)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.vertical, 4)
            .listRowBackground(AppTheme.sheetListRowBackground)

            if trustedFingerprint != nil {
                Button("Reset Trusted Host Key", role: .destructive) {
                    trustedHostKeyStore.resetTrustedHostKey(hostID: host.id)
                    refreshTrustedFingerprint()
                }
                .listRowBackground(AppTheme.sheetListRowBackground)
            }
        }
    }

    private var deleteHostSection: some View {
        Section {
            SheetDestructiveActionButton { showDeleteConfirmation = true }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
                .listRowSeparator(.hidden)
        }
    }

    @ViewBuilder
    private func duplicateHostDialogActions(
        hostDraft: AgenTTYHostDraft,
        existingHost: AgenTTYHost
    ) -> some View {
        Button("Replace \"\(existingHost.label)\"") {
            validateConnection(for: PendingHostSave(hostDraft: hostDraft, target: .existing(existingHost)))
        }
        Button("Keep Both") {
            validateConnection(for: PendingHostSave(hostDraft: hostDraft, target: .newHost))
        }
        Button("Cancel", role: .cancel) {}
    }

    private func confirmDeleteHost() {
        guard case .edit(let host) = mode else { return }
        if let credentialID = host.authentication.credentialID {
            try? passwordStore.deletePassword(for: credentialID)
        }
        hostStore.deleteHost(id: host.id)
        onFinished()
    }

    @ViewBuilder
    private var reachabilityStatusSection: some View {
        Section {
            reachabilityStatusRow
            if let connectionMethod {
                connectionMethodStatusRow(method: connectionMethod)
            }

            if shouldShowReachabilityActions {
                reachabilityActionsRow
            }
        } header: {
            Text("Status")
        }
    }

    private var reachabilityStatusRow: some View {
        HStack(spacing: 12) {
            Image(systemName: reachabilityIndicatorState.symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AppTheme.secondaryText)
                .frame(width: 18)

            Text("Reachability")
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 4)

            DetailReachabilityStatusPill(state: reachabilityIndicatorState)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func connectionMethodStatusRow(method: AgenTTYHostConnectionMethod) -> some View {
        HStack(spacing: 12) {
            Image(systemName: method.symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AppTheme.secondaryText)
                .frame(width: 18)

            Text("Current Path")
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 4)

            DetailConnectionMethodPill(method: method)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private var reachabilityActionsRow: some View {
        HStack(spacing: 0) {
            Button {
                retryReachability()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(canRetryReachability ? AppTheme.secondaryText : AppTheme.secondaryText.opacity(0.5))
                    Text("Retry")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(canRetryReachability ? AppTheme.primaryText : AppTheme.secondaryText.opacity(0.7))
                }
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!canRetryReachability)

            Rectangle()
                .fill(AppTheme.surfaceOrnamentStroke)
                .frame(width: 0.5, height: 20)

            Button {
                record(setupEvent(.troubleshootOpened))
                showReachabilityTroubleshooting = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AppTheme.secondaryText)
                    Text("Troubleshoot")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AppTheme.primaryText)
                }
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    @ViewBuilder
    private var tailscaleSetupSection: some View {
        Section {
            infoRow(
                icon: "point.3.connected.trianglepath.dotted",
                title: "Tailscale Selected",
                subtitle: "This pairing is using the host's Tailscale hostname. \(tailscaleReachabilityReminder)"
            )
        } footer: {
            Text("AgenTTY will run a reachability check before saving so you can fix the address first if this iPhone cannot currently reach the host.")
        }
    }

    @ViewBuilder
    private var automaticReviewWarningsSection: some View {
        Section {
            ForEach(automaticReviewWarnings, id: \.title) { warning in
                HostInfoRow(
                    icon: warning.icon,
                    title: warning.title,
                    subtitle: warning.subtitle
                )
            }
        } header: {
            Text("Review Warnings")
        } footer: {
            Text("AgenTTY detected one or more details that may need manual confirmation before this host is saved.")
        }
    }

    @ViewBuilder
    private var manualKeySection: some View {
        Section {
            keyPickerContent
        } header: {
            Text("Private Key")
        }
    }

    @ViewBuilder
    private var oneTimePasswordKeySection: some View {
        Section {
            keyPickerContent
        } header: {
            Text("Private Key")
        } footer: {
            Text("AgenTTY will install this key during the first login, then delete the stored password and keep the host on key auth.")
        }
    }

    private func hostDetailsSection(includePasswordField: Bool) -> some View {
        Section {
            fieldRow(
                icon: "tag",
                label: "Label",
                placeholder: "Host label",
                text: $draft.label,
                field: .label,
                isValid: draft.isLabelValid,
                autocapitalization: .words,
                submitLabel: .next
            ) { focusedField = .address }

            fieldRow(
                icon: "network",
                label: "Host",
                placeholder: "IP or hostname",
                text: $draft.address,
                field: .address,
                isValid: draft.isAddressValid,
                keyboardType: .URL,
                submitLabel: .next
            ) { focusedField = .port }

            if let hostAddressNormalizationNote {
                infoRow(
                    icon: "textformat",
                    title: "Host Normalized",
                    subtitle: hostAddressNormalizationNote
                )
            }

            fieldRow(
                icon: "point.3.connected.trianglepath.dotted",
                label: "Port",
                placeholder: "22",
                text: $draft.portText,
                field: .port,
                isValid: draft.isPortValid,
                keyboardType: .numberPad,
                submitLabel: .next
            ) { focusedField = .username }

            fieldRow(
                icon: "person",
                label: "User",
                placeholder: "SSH username",
                text: $draft.username,
                field: .username,
                isValid: draft.isUsernameValid,
                submitLabel: includePasswordField ? .next : .done
            ) {
                if includePasswordField {
                    focusedField = .password
                } else {
                    commitSave()
                }
            }

            if includePasswordField {
                secureFieldRow(
                    icon: "lock",
                    label: "Password",
                    placeholder: storedPasswordAvailable ? "Stored password available" : "SSH password",
                    text: $draft.password,
                    field: .password,
                    isValid: !draft.normalizedPassword.isEmpty || storedPasswordAvailable,
                    onSubmit: commitSave
                )
            }
        } header: {
            Text("Connection Details")
        }
    }

    @ViewBuilder
    private var keyPickerContent: some View {
        if availableKeys.isEmpty {
            Button {
                showSSHKeyCreation = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "key.badge.plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.orange)
                        .frame(width: 18)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("No usable SSH keys available.")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(AppTheme.primaryText)

                        Text("Tap to create one.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.secondaryText)
                }
                .padding(.vertical, 4)
                .contentShape(.rect)
            }
            .listRowBackground(AppTheme.sheetListRowBackground)
        } else {
            SheetPickerRow(icon: "key", label: "Key", selection: selectedKeyPickerSelection) {
                ForEach(availableKeys) { key in
                    Text(key.name).tag(HostKeyPickerSelection.existing(key.id))
                }

                Label("Add New Key...", systemImage: "plus")
                    .tag(HostKeyPickerSelection.addNew)
            }
        }
    }

    private func refreshTrustedFingerprint() {
        guard let host = mode.existing else {
            trustedFingerprint = nil
            return
        }

        trustedFingerprint = trustedHostKeyStore.trustedFingerprint(
            hostID: host.id,
            address: host.address,
            port: host.port
        )
    }

    private func refreshStoredPasswordAvailability() {
        guard case .passwordBootstrap(_, let credentialID) = mode.existing?.authentication else {
            storedPasswordAvailable = false
            return
        }
        storedPasswordAvailable = passwordStore.hasPassword(for: credentialID)
    }

    private func infoRow(icon: String, title: String, subtitle: String) -> some View {
        HostInfoRow(icon: icon, title: title, subtitle: subtitle)
    }

    private func fieldRow(
        icon: String,
        label: String,
        placeholder: String,
        text: Binding<String>,
        field: FormField,
        isValid: Bool,
        keyboardType: UIKeyboardType = .default,
        autocapitalization: TextInputAutocapitalization = .never,
        submitLabel: SubmitLabel = .next,
        onSubmit: @escaping () -> Void
    ) -> some View {
        SheetFormFieldRow(
            icon: icon,
            label: label,
            placeholder: placeholder,
            text: text,
            field: field,
            focusedField: $focusedField,
            isValid: isValid,
            keyboardType: keyboardType,
            autocapitalization: autocapitalization,
            submitLabel: submitLabel,
            onSubmit: onSubmit
        )
    }

    private func secureFieldRow(
        icon: String,
        label: String,
        placeholder: String,
        text: Binding<String>,
        field: FormField,
        isValid: Bool,
        onSubmit: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(
                    focusedField == field ? AppTheme.primaryText : AppTheme.secondaryText
                )
                .frame(width: 18)

            Text(label)
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 4)

            SecureField(placeholder, text: text)
                .multilineTextAlignment(.trailing)
                .textContentType(.password)
                .focused($focusedField, equals: field)
                .submitLabel(.done)
                .onSubmit(onSubmit)

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(.green.opacity(0.7))
                .opacity(isValid ? 1 : 0)
                .scaleEffect(isValid ? 1 : 0.5)
                .frame(width: 16)
                .animation(.spring(duration: 0.3, bounce: 0.3), value: isValid)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func syncSelectedKeyIfNeeded() {
        guard let selectedKeyID = draft.selectedKeyID else {
            draft.selectedKeyID = availableKeys.first?.id
            return
        }

        guard availableKeys.contains(where: { $0.id == selectedKeyID }) else {
            draft.selectedKeyID = availableKeys.first?.id
            return
        }
    }

    private func resolvedAuthentication() -> AgenTTYHostAuthentication? {
        guard let selectedKeyID = draft.selectedKeyID,
              availableKeys.contains(where: { $0.id == selectedKeyID }) else {
            return nil
        }

        switch draft.setupMethod {
        case .oneTimePassword:
            let credentialID = draft.passwordCredentialID ?? UUID()
            return .passwordBootstrap(targetKeyID: selectedKeyID, credentialID: credentialID)
        case .manual, .automaticReview:
            return .key(selectedKeyID)
        }
    }

    private func persistPasswordIfNeeded(authentication: AgenTTYHostAuthentication) throws {
        guard case .passwordBootstrap(_, let credentialID) = authentication else { return }
        if !draft.normalizedPassword.isEmpty {
            try passwordStore.storePassword(draft.normalizedPassword, credentialID: credentialID)
            storedPasswordAvailable = true
            draft.passwordCredentialID = credentialID
            draft.password = ""
        }
    }

    private func cleanupReplacedPasswordCredential(
        previousAuthentication: AgenTTYHostAuthentication?,
        nextAuthentication: AgenTTYHostAuthentication
    ) {
        guard let previousCredentialID = previousAuthentication?.credentialID else { return }
        if nextAuthentication.credentialID == previousCredentialID {
            return
        }
        try? passwordStore.deletePassword(for: previousCredentialID)
    }

    private func commitSave() {
        guard !isSaving,
              isFormValid,
              let authentication = resolvedAuthentication(),
              let hostDraft = draft.makeHostDraft(authentication: authentication) else {
            return
        }
        record(setupEvent(.saveTapped))

        if let host = mode.existing {
            validateConnection(for: PendingHostSave(hostDraft: hostDraft, target: .existing(host)))
            return
        }
        switch hostStore.addHostMatch(for: hostDraft, relatedAddresses: draft.pairingCandidateAddresses) {
        case .exact(let host):
            validateConnection(for: PendingHostSave(hostDraft: hostDraft, target: .existing(host)))
        case .related(let host):
            saveStep = .resolvingDuplicate(hostDraft, existing: host)
        case nil:
            validateConnection(for: PendingHostSave(hostDraft: hostDraft, target: .newHost))
        }
    }

    private func shouldValidateConnectionBeforeSave(for hostDraft: AgenTTYHostDraft) -> Bool {
        switch mode {
        case .add:
            return true
        case .edit(let host):
            return host.address != hostDraft.address
                || host.port != hostDraft.port
                || host.username != hostDraft.username
                || host.authentication != hostDraft.authentication
        }
    }

    private func finishSave(
        with pendingSave: PendingHostSave,
        overriding failure: HostValidationFailure? = nil
    ) {
        do {
            let hostID: UUID
            let hostDraft: AgenTTYHostDraft
            switch pendingSave.target {
            case .newHost:
                hostDraft = pendingSave.hostDraft
                try persistPasswordIfNeeded(authentication: hostDraft.authentication)
                hostID = addAndSelectHost(hostDraft, in: hostStore)
            case .existing(let host):
                hostDraft = resolvedReplacementDraft(pendingSave.hostDraft, existingHost: host)
                try persistPasswordIfNeeded(authentication: hostDraft.authentication)
                _ = hostStore.updateHost(id: host.id, with: hostDraft)
                cleanupReplacedPasswordCredential(
                    previousAuthentication: host.authentication,
                    nextAuthentication: hostDraft.authentication
                )
                if mode.isAdd { hostStore.selectHost(id: host.id) }
                hostID = host.id
            }
            try persistPinnedHostKeysIfNeeded(
                hostID: hostID,
                hostDraft: hostDraft,
                pinnedSSHHostPublicKeys: draft.pinnedSSHHostPublicKeys
            )

            var event = setupEvent(failure?.saveStage ?? .saveSucceeded, hostID: hostID)
            event.savedHostCount = hostStore.hosts.count
            if case .unverified(let outcome) = failure {
                event.verification = AgenTTYAnalyticsVerificationPayload(attemptCount: 1, failure: outcome)
            }
            record(event)
            onFinished()
        } catch {
            errorMessage = error.localizedDescription
            var event = setupEvent(.failed)
            event.error = AgenTTYAnalyticsHostSetupErrorPayload(
                category: .save,
                message: error.localizedDescription
            )
            record(event)
        }
    }

    private func persistPinnedHostKeysIfNeeded(
        hostID: UUID,
        hostDraft: AgenTTYHostDraft,
        pinnedSSHHostPublicKeys: [String]
    ) throws {
        guard !pinnedSSHHostPublicKeys.isEmpty else {
            return
        }
        try trustedHostKeyStore.storePinnedHostKeys(
            hostID: hostID,
            address: hostDraft.address,
            port: hostDraft.port,
            openSSHPublicKeys: pinnedSSHHostPublicKeys
        )
    }

    private func warningMessage(for failure: HostValidationFailure) -> String {
        let guidance = failure.guidance
        switch failure {
        case .unreachable(let error):
            var lines = [guidance.message]
            if error.failureSubtype == .dns {
                lines.append(guidance.suggestions.map { "\($0.title): \($0.subtitle)" }.joined(separator: "\n"))
            }
            if draft.isUsingSuggestedTailscaleAddress {
                lines.append(tailscaleReachabilityReminder)
            }
            lines.append("You can go back and edit the host, or save it anyway.")
            return lines.joined(separator: "\n\n")
        case .unverified:
            return "\(guidance.message)\n\nYou can keep editing this host, troubleshoot it, or save it anyway."
        }
    }

    private func retryReachability() {
        guard let host = mode.existing else { return }
        reachabilityMonitor.forceRefresh(hostID: host.id)
    }

    private var automaticReviewWarnings: [(icon: String, title: String, subtitle: String)] {
        guard draft.setupMethod == .automaticReview else { return [] }

        var warnings: [(icon: String, title: String, subtitle: String)] = []
        if draft.detectedUsernameSuspicious == true {
            warnings.append((
                icon: "exclamationmark.triangle",
                title: "Username Looks Unreliable",
                subtitle: "AgenTTY had to fall back while resolving the host username. Double-check it before saving."
            ))
        } else if draft.detectedUsernameSource == .envUser {
            warnings.append((
                icon: "exclamationmark.triangle",
                title: "Username Needs Review",
                subtitle: "The host username came from the shell environment instead of the authoritative id command."
            ))
        }

        if let candidate = draft.selectedPairingCandidate,
           AgenTTYPairingHostCandidateRanking.isLowConfidence(kind: candidate.kind) {
            warnings.append((
                icon: "exclamationmark.triangle",
                title: "Host Address May Be Local-Only",
                subtitle: "This host suggestion may not resolve reliably from the iPhone unless both devices share the same local network."
            ))
        }

        if draft.continuedWithoutVerifiedConnection {
            warnings.append((
                icon: "antenna.radiowaves.left.and.right.slash",
                title: "Connection Was Not Fully Verified",
                subtitle: "AgenTTY completed key setup, but it could not verify a usable terminal session before this review step."
            ))
        }

        return warnings
    }

    private func setupEvent(
        _ stage: AgenTTYAnalyticsHostSetupStage,
        hostID: UUID? = nil
    ) -> AgenTTYAnalyticsHostSetupFlowEvent {
        var event = AgenTTYAnalyticsHostSetupFlowEvent(
            stage: stage,
            flowID: draft.automaticFlowID ?? localHostSetupFlowID,
            draft: draft,
            isEdit: !mode.isAdd
        )
        event.hostID = mode.existing?.id ?? hostID
        return event
    }

    private func record(_ event: AgenTTYAnalyticsHostSetupFlowEvent) {
        Task { await analyticsClient.recordHostSetupFlow(event) }
    }

    private func validateConnection(for pendingSave: PendingHostSave) {
        guard shouldValidateConnectionBeforeSave(for: pendingSave.hostDraft) else {
            finishSave(with: pendingSave)
            return
        }

        saveStep = .validating(Task {
            let failure: HostValidationFailure?
            do {
                failure = try await validationFailure(for: pendingSave)
            } catch is CancellationError {
                if !Task.isCancelled { saveStep = .editing }
                return
            } catch let error as AgenTTYHostReachabilityError {
                var event = setupEvent(.failed)
                event.reachability = AgenTTYAnalyticsReachabilityPayload(
                    attemptCount: 1,
                    failureSubtype: error.failureSubtype
                )
                event.error = AgenTTYAnalyticsHostSetupErrorPayload(
                    category: .reachability,
                    message: error.localizedDescription
                )
                record(event)
                event.reportFailureToSentry(context: "host_detail_reachability_failed")
                failure = .unreachable(error)
            } catch {
                let outcome = SSHClientSession.preflightFailureOutcome(for: error)
                let event = verificationFailedEvent(outcome, message: error.localizedDescription)
                record(event)
                event.reportFailureToSentry(context: "host_detail_verification_failed")
                failure = .unverified(outcome)
            }

            lastValidationFailure = failure
            if let failure {
                saveStep = .validationFailed(pendingSave, failure)
            } else {
                saveStep = .editing
                finishSave(with: pendingSave)
            }
        })
    }

    private func validationFailure(for pendingSave: PendingHostSave) async throws -> HostValidationFailure? {
        let hostDraft = pendingSave.hostDraft
        if case .passwordBootstrap = hostDraft.authentication {
            try await AgenTTYHostReachabilityProbe.verifyReachable(host: hostDraft.address, port: hostDraft.port)
            try Task.checkCancellation()
            return nil
        }

        let hostID = pendingSave.target.existingHostID ?? UUID()
        var startedEvent = setupEvent(.verificationStarted, hostID: hostID)
        startedEvent.verification = AgenTTYAnalyticsVerificationPayload(attemptCount: 1)
        record(startedEvent)
        let result = try await verifyHostConnection(
            hostDraft: hostDraft,
            hostID: hostID,
            keyStore: keyStore,
            trustedHostKeyStore: trustedHostKeyStore
        )
        try Task.checkCancellation()
        switch result {
        case .succeeded:
            var event = setupEvent(.verificationSucceeded, hostID: hostID)
            event.verification = AgenTTYAnalyticsVerificationPayload(attemptCount: 1)
            record(event)
            return nil
        case .failed(let outcome):
            record(verificationFailedEvent(outcome, message: outcome.rawReason, hostID: hostID))
            return .unverified(outcome)
        }
    }

    private func verificationFailedEvent(
        _ outcome: AgenTTYSSHTerminationOutcome,
        message: String,
        hostID: UUID? = nil
    ) -> AgenTTYAnalyticsHostSetupFlowEvent {
        var event = setupEvent(.verificationFailed, hostID: hostID)
        event.verification = AgenTTYAnalyticsVerificationPayload(attemptCount: 1, failure: outcome)
        event.error = AgenTTYAnalyticsHostSetupErrorPayload(
            category: .connectionVerification,
            message: message
        )
        return event
    }

    private func resolvedReplacementDraft(
        _ hostDraft: AgenTTYHostDraft,
        existingHost: AgenTTYHost
    ) -> AgenTTYHostDraft {
        guard draft.setupMethod == .automaticReview,
              let automaticOriginalAddress = draft.automaticOriginalAddress,
              hostDraft.label == automaticOriginalAddress,
              hostDraft.label != existingHost.label,
              let preservedLabelDraft = AgenTTYHostDraft(
                label: existingHost.label,
                address: hostDraft.address,
                usesTailscaleAddress: hostDraft.usesTailscaleAddress,
                port: hostDraft.port,
                username: hostDraft.username,
                authentication: hostDraft.authentication,
                connectionRoutePolicy: hostDraft.connectionRoutePolicy,
                relayHostID: hostDraft.relayHostID
              ) else {
            return hostDraft
        }

        return preservedLabelDraft
    }
}

@safe
private struct DetailReachabilityStatusPill: View {
    let state: HostReachabilityIndicatorState

    var body: some View {
        HStack(spacing: 4) {
            if state == .checking {
                ProgressView()
                    .controlSize(.small)
                    .tint(state.tint)
            } else {
                Image(systemName: state.symbolName)
                    .font(.system(size: 12, weight: .semibold))
            }

            Text(state.statusText)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
        }
        .foregroundStyle(state.tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(state.tint.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .stroke(state.tint.opacity(0.3), lineWidth: 1)
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

@safe
private struct DetailConnectionMethodPill: View {
    let method: AgenTTYHostConnectionMethod

    private var tint: Color {
        switch method {
        case .localNetwork:
            .blue
        case .publicInternet:
            .teal
        case .tailscale:
            .cyan
        case .relay:
            .orange
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: method.symbolName)
                .font(.system(size: 12, weight: .semibold))

            Text(method.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.9)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(
            Capsule()
                .stroke(tint.opacity(0.3), lineWidth: 1)
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

@safe
private struct HostReachabilityTroubleshootingGuidanceSection: View {
    let suggestions: [AgenTTYSSHRecoverySuggestion]?

    var body: some View {
        Section {
            if let suggestions, !suggestions.isEmpty {
                ForEach(suggestions, id: \.self) { suggestion in
                    HostInfoRow(
                        icon: suggestion.icon,
                        title: suggestion.title,
                        subtitle: suggestion.subtitle
                    )
                }
            } else {
                HostInfoRow(
                    icon: "wifi",
                    title: "Reachability matters",
                    subtitle: "Make sure the iPhone can reach the host on the same LAN, by public hostname or IP, or through Tailscale on both devices."
                )
                HostInfoRow(
                    icon: "point.3.connected.trianglepath.dotted",
                    title: "Verify SSH is listening",
                    subtitle: "Check that the host name and port are correct and that the SSH service is running on that port."
                )
                HostInfoRow(
                    icon: "point.3.connected.trianglepath.dotted",
                    title: "Tailscale note",
                    subtitle: "If you want to use Tailscale, confirm that Tailscale is running and connected on both devices."
                )
            }
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text("Use these checks to confirm the host details, authentication, and runtime setup before retrying.")
        }
    }
}

@safe
private struct HostReachabilityTroubleshootingView: View {
    let draft: HostFormDraft
    let failureMessage: String?
    let validationFailure: HostValidationFailure?

    var body: some View {
        List {
            Section {
                HostInfoRow(
                    icon: "network",
                    title: "Host",
                    subtitle: draft.normalizedAddress
                )
                HostInfoRow(
                    icon: "point.3.connected.trianglepath.dotted",
                    title: "Port",
                    subtitle: draft.portText
                )
            } header: {
                Text("Current Details")
            }

            if let failureMessage {
                Section {
                    HostInfoRow(
                        icon: "exclamationmark.triangle",
                        title: "Most Recent Result",
                        subtitle: failureMessage
                    )
                }
            }

            HostReachabilityTroubleshootingGuidanceSection(suggestions: validationFailure?.guidance.suggestions)
        }
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Troubleshoot")
        .navigationBarTitleDisplayMode(.inline)
    }

}

@safe
struct AutomaticHostSetupTroubleshootingView: View {
    @Environment(AgenTTYSSHKeyStore.self) private var keyStore

    let trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    let onContinueToReview: (HostFormDraft) -> Void

    @State private var draft: HostFormDraft
    @State private var isTesting = false
    @State private var errorMessage: String?
    @State private var status: VerificationStatus
    @FocusState private var focusedField: FormField?

    private enum FormField: Hashable {
        case address
        case port
        case username
    }

    private enum VerificationStatus {
        case failed(address: String, outcome: AgenTTYSSHTerminationOutcome?)
        case succeeded

        var isVerified: Bool {
            if case .succeeded = self {
                return true
            }
            return false
        }
    }

    init(
        draft: HostFormDraft,
        trustedHostKeyStore: AgenTTYTrustedHostKeyStore,
        onContinueToReview: @escaping (HostFormDraft) -> Void
    ) {
        self.trustedHostKeyStore = trustedHostKeyStore
        self.onContinueToReview = onContinueToReview
        _draft = State(initialValue: draft)
        _status = State(
            initialValue: .failed(address: draft.normalizedAddress, outcome: draft.automaticVerificationFailureOutcome)
        )
    }

    private var canRetry: Bool {
        !isTesting && draft.isAddressValid && draft.isPortValid && draft.isUsernameValid
    }

    private var canUseNextSuggestion: Bool {
        draft.pairingHostCandidates.count > 1 && !isTesting
    }

    private var hostAddressNormalizationNote: String? {
        guard !draft.address.isEmpty else { return nil }
        let normalizedAddress = draft.normalizedAddress
        guard !normalizedAddress.isEmpty, normalizedAddress != draft.address else { return nil }
        return "AgenTTY will test and save this host as \(normalizedAddress)."
    }

    private var guidance: AgenTTYSSHRecoveryDescription? {
        if case .failed(_, let outcome?) = status {
            return AgenTTYSSHRecoveryGuidance.guidance(for: outcome)
        }
        return nil
    }

    var body: some View {
        List {
            Section {
                statusRow(
                    icon: "key.fill",
                    tint: .green,
                    title: "SSH Key Authorized",
                    subtitle: "AgenTTY successfully installed or confirmed its SSH key on the host."
                )
                switch status {
                case .failed(let address, _):
                    statusRow(
                        icon: "exclamationmark.triangle",
                        tint: .yellow,
                        title: guidance?.title ?? "Verification Failed",
                        subtitle: "\(address): \(guidance?.message ?? "AgenTTY could not verify that this host is ready for a usable terminal session.")"
                    )
                case .succeeded:
                    statusRow(
                        icon: "checkmark.circle",
                        tint: .green,
                        title: "Host Verified",
                        subtitle: "AgenTTY reached a usable terminal session with the current host details."
                    )
                }
            } header: {
                Text("Setup Status")
            } footer: {
                Text("Authentication setup finished on the host, but AgenTTY still needs a full verified terminal path from this iPhone before the host can be used normally.")
            }

            Section {
                SheetFormFieldRow(
                    icon: "network",
                    label: "Host",
                    placeholder: "IP or hostname",
                    text: $draft.address,
                    field: .address,
                    focusedField: $focusedField,
                    isValid: draft.isAddressValid,
                    keyboardType: .URL,
                    submitLabel: .next,
                    onSubmit: { focusedField = .port }
                )

                if let hostAddressNormalizationNote {
                    statusRow(
                        icon: "textformat",
                        tint: .yellow,
                        title: "Host Normalized",
                        subtitle: hostAddressNormalizationNote
                    )
                }

                SheetFormFieldRow(
                    icon: "point.3.connected.trianglepath.dotted",
                    label: "Port",
                    placeholder: "22",
                    text: $draft.portText,
                    field: .port,
                    focusedField: $focusedField,
                    isValid: draft.isPortValid,
                    keyboardType: .numberPad,
                    submitLabel: .next,
                    onSubmit: { focusedField = .username }
                )

                SheetFormFieldRow(
                    icon: "person",
                    label: "User",
                    placeholder: "SSH username",
                    text: $draft.username,
                    field: .username,
                    focusedField: $focusedField,
                    isValid: draft.isUsernameValid,
                    submitLabel: .go,
                    onSubmit: { retryCurrentValues() }
                )
            } header: {
                Text("Connection Details")
            } footer: {
                Text("These are the values AgenTTY detected from pairing. Update them here if they look wrong, then test again.")
            }

            HostReachabilityTroubleshootingGuidanceSection(suggestions: guidance?.suggestions)

            if let errorMessage {
                Section {
                    HostInfoRow(
                        icon: "exclamationmark.triangle",
                        title: "Most Recent Error",
                        subtitle: errorMessage
                    )
                }
            }
        }
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .disabled(isTesting)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Check Connection")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        retryCurrentValues()
                    } label: {
                        HStack(spacing: 8) {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Try Again")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canRetry)

                    if canUseNextSuggestion {
                        Button {
                            useNextSuggestion()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.right.circle")
                                Text("Use Next Suggestion")
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.glass)
                    }
                }

                if status.isVerified {
                    Button {
                        continueToReview(verified: true)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle")
                            Text("Continue to Review")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Color.green.opacity(0.15))
                } else {
                    Button {
                        continueToReview(verified: false)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                            Text("Continue Anyway")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glass)
                    .tint(Color.red.opacity(0.15))
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }

    private func statusRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(AppTheme.primaryText)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
            }

            Spacer(minLength: 4)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func retryCurrentValues() {
        guard canRetry else { return }
        guard let selectedKeyID = draft.selectedKeyID else {
            errorMessage = "The selected SSH key is unavailable."
            return
        }
        guard let hostDraft = draft.makeHostDraft(authentication: .key(selectedKeyID)) else {
            return
        }

        let testedAddress = draft.normalizedAddress
        errorMessage = nil
        isTesting = true
        Task {
            defer { isTesting = false }

            do {
                let result = try await verifyHostConnection(
                    hostDraft: hostDraft,
                    hostID: UUID(),
                    keyStore: keyStore,
                    trustedHostKeyStore: trustedHostKeyStore,
                    pinnedSSHHostPublicKeys: draft.pinnedSSHHostPublicKeys
                )
                switch result {
                case .succeeded:
                    status = .succeeded
                    draft.automaticVerificationFailureOutcome = nil
                    errorMessage = nil
                case .failed(let outcome):
                    status = .failed(address: testedAddress, outcome: outcome)
                    draft.automaticVerificationFailureOutcome = outcome
                    errorMessage = AgenTTYSSHRecoveryGuidance.guidance(for: outcome).message
                }
            } catch {
                status = .failed(address: testedAddress, outcome: nil)
                draft.automaticVerificationFailureOutcome = nil
                errorMessage = error.localizedDescription
            }
        }
    }

    private func useNextSuggestion() {
        guard !draft.pairingHostCandidates.isEmpty else { return }
        let currentIndex = draft.pairingHostCandidates.firstIndex {
            AgenTTYHostStore.normalizedAddress($0.value) == AgenTTYHostStore.normalizedAddress(draft.normalizedAddress)
        } ?? -1
        let nextIndex = (currentIndex + 1) % draft.pairingHostCandidates.count
        let nextCandidate = draft.pairingHostCandidates[nextIndex]
        draft.setAutomaticConnectionValues(
            address: nextCandidate.value,
            port: draft.parsedPort ?? AgenTTYConnection.defaultPort,
            username: draft.normalizedUsername
        )
        draft.suggestedTailscaleAddress = nextCandidate.usesTailscale ? nextCandidate.value : nil
        retryCurrentValues()
    }

    private func continueToReview(verified: Bool) {
        let shouldSyncLabel = draft.label.isEmpty
            || draft.label == draft.automaticOriginalAddress
            || draft.pairingCandidateAddresses.contains(
                AgenTTYHostStore.normalizedAddress(draft.label)
            )
        if shouldSyncLabel {
            draft.label = draft.normalizedAddress
        }
        draft.continuedWithoutVerifiedConnection = !verified
        onContinueToReview(draft)
    }
}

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
private func verifyHostConnection(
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

extension AgenTTYPairingSessionCompletionMetadata {
    var analyticsHostEnvironment: AgenTTYAnalyticsHostEnvironmentPayload? {
        platform.flatMap { AgenTTYAnalyticsHostPlatform(rawValue: $0.lowercased()) }.map {
            AgenTTYAnalyticsHostEnvironmentPayload(platform: $0, flags: hostEnvironmentFlags)
        }
    }
}

extension AgenTTYAnalyticsHostSetupFlowEvent {
    init(stage: AgenTTYAnalyticsHostSetupStage, flowID: String, draft: HostFormDraft, isEdit: Bool) {
        self.init(
            flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                id: flowID,
                method: draft.setupMethod.analyticsMethod,
                stage: stage,
                isEdit: isEdit,
                usesTailscaleAddress: draft.isUsingSuggestedTailscaleAddress
            ),
            detectedUsername: AgenTTYAnalyticsDetectedUsernamePayload(
                username: draft.normalizedUsername.isEmpty ? nil : draft.normalizedUsername,
                source: draft.detectedUsernameSource,
                isSuspicious: draft.detectedUsernameSuspicious
            ),
            edits: draft.automaticHostEdited.map {
                AgenTTYAnalyticsHostSetupEditsPayload(
                    host: $0,
                    port: draft.automaticPortEdited,
                    username: draft.automaticUsernameEdited
                )
            },
            candidates: AgenTTYAnalyticsCandidateSummaryPayload(
                draft.pairingHostCandidates,
                selected: draft.selectedPairingCandidate
            ),
            hostEnvironment: draft.automaticHostEnvironment
        )
    }

    init(
        stage: AgenTTYAnalyticsHostSetupStage,
        flowID: String,
        completion: AgenTTYPairingSessionCompletionMetadata?,
        selectedCandidate: AgenTTYResolvedPairingHostCandidate?,
        usesTailscaleAddress: Bool
    ) {
        self.init(
            flow: AgenTTYAnalyticsHostSetupFlowInfoPayload(
                id: flowID,
                method: .automatic,
                stage: stage,
                isEdit: false,
                usesTailscaleAddress: usesTailscaleAddress
            ),
            detectedUsername: AgenTTYAnalyticsDetectedUsernamePayload(
                username: completion?.detectedUsername,
                source: completion?.detectedUsernameSource,
                isSuspicious: completion?.detectedUsernameSuspicious
            ),
            candidates: AgenTTYAnalyticsCandidateSummaryPayload(
                completion.map(AgenTTYPairingHostCandidateRanking.resolvedCandidates(from:)) ?? [],
                selected: selectedCandidate
            ),
            hostEnvironment: completion?.analyticsHostEnvironment
        )
    }

    func reportFailureToSentry(context: String) {
        var data: [String: String] = [
            "flow_id": flow.id ?? "none",
            "method": flow.method.rawValue,
            "stage": flow.stage.rawValue,
            "uses_tailscale_address": String(flow.usesTailscaleAddress),
            "error_category": error?.category.rawValue ?? "none",
            "host_platform": hostEnvironment?.platform.rawValue ?? "unknown",
            "selected_candidate_kind": candidates?.selected?.kind.rawValue ?? "none",
            "selected_candidate_source": candidates?.selected?.source.rawValue ?? "none",
            "selected_candidate_rank": candidates?.selected.map { String($0.rank) } ?? "none",
            "candidate_count": candidates?.count.map(String.init) ?? "none",
            "high_confidence_candidate_count": candidates?.highConfidenceCount.map(String.init) ?? "none",
            "all_low_confidence_candidates": candidates?.allLowConfidence.map(String.init) ?? "none",
        ]
        if let reachability {
            data["probe_attempt_count"] = String(reachability.attemptCount)
        }
        if let verification {
            data["verification_attempt_count"] = String(verification.attemptCount)
            data["verification_failure_stage"] = verification.failureStage?.rawValue ?? "none"
            data["verification_disconnect_category"] = verification.disconnectCategory?.rawValue ?? "none"
        }
        if let flags = hostEnvironment?.flags, !flags.isEmpty {
            data["host_environment_flags"] = flags.map(\.rawValue).joined(separator: ",")
        }

        AgenTTYSentryService.captureHandledError(
            message: error?.message ?? "Host setup failed.",
            context: context,
            data: data
        )
    }
}

extension AgenTTYAnalyticsVerificationPayload {
    init(attemptCount: Int, failure: AgenTTYSSHTerminationOutcome? = nil) {
        self.init(
            attemptCount: attemptCount,
            failureStage: failure?.failureStage?.analyticsValue,
            disconnectCategory: failure?.category.analyticsValue
        )
    }
}

private extension AgenTTYAnalyticsDetectedUsernamePayload {
    init?(username: String?, source: AgenTTYPairingDetectedUsernameSource?, isSuspicious: Bool?) {
        guard username != nil || source != nil || isSuspicious != nil else { return nil }
        self.init(value: username, source: source, suspicious: isSuspicious)
    }
}

private extension AgenTTYAnalyticsCandidateSummaryPayload {
    init?(
        _ candidates: [AgenTTYResolvedPairingHostCandidate],
        selected: AgenTTYResolvedPairingHostCandidate?
    ) {
        guard let selected = selected ?? candidates.first else { return nil }
        let index = candidates.firstIndex {
            $0.value.caseInsensitiveCompare(selected.value) == .orderedSame
        }
        let selectedPayload: AgenTTYAnalyticsSelectedCandidatePayload? = if let source = selected.source, let index {
            AgenTTYAnalyticsSelectedCandidatePayload(
                value: selected.value,
                kind: selected.kind,
                source: source,
                rank: index + 1
            )
        } else {
            nil
        }
        let highConfidenceCount = candidates.count {
            !AgenTTYPairingHostCandidateRanking.isLowConfidence(kind: $0.kind)
        }
        self.init(
            selected: selectedPayload,
            allValues: candidates.map(\.value),
            count: candidates.count,
            highConfidenceCount: highConfidenceCount,
            allLowConfidence: highConfidenceCount == 0
        )
    }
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
