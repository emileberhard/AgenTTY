import SwiftUI
import UIKit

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
            trustedHostKeyStore: trustedHostKeyStore,
            pinnedSSHHostPublicKeys: draft.pinnedSSHHostPublicKeys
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
