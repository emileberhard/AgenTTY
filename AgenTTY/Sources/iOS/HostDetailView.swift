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
    @State private var showTrustResetConfirmation = false
    @State private var showSSHKeyCreation = false
    @State private var trustedFingerprint: String?
    @State private var errorMessage: String?
    @State private var saveStep: SaveStep = .editing
    @State private var lastValidationFailure: HostValidationFailure?
    @State private var didRecordStartedAnalytics = false
    @State private var storedPasswordAvailable = false
    @State private var showReachabilityTroubleshooting = false
    @State private var localHostSetupFlowID = UUID().uuidString.lowercased()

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

    private var liveConnectionMethod: AgenTTYHostConnectionMethod? {
        guard let host = mode.existing, host.id == hostStore.activeHostID,
              inputRouter.hostConnectionPhase.allowsHostInteraction else { return nil }
        return inputRouter.hostConnectionMethod
    }

    private var reachabilityTracker: HostListReachabilityTracker? {
        guard let host = mode.existing else { return nil }
        return reachabilityMonitor.trackersByHostID[host.id]
    }

    private var directReachability: HostReachabilityState {
        reachabilityTracker?.indicatorState ?? .checking
    }

    private var tailscaleReachabilityReminder: String {
        "Tailscale must be connected on this device."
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
            case .oneTimePassword:
                hostDetailsSection(includePasswordField: true)
                oneTimePasswordKeySection
            }

            if case .edit = mode {
                trustedHostKeySection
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
                failureMessage: reachabilityTracker?.lastFailureMessage,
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
        } message: { duplicate in
            Text("This looks like the same machine as “\(duplicate.existingHost.label)”.")
        }
        .sheetDestructiveAlert(
            title: "Delete “\(mode.existing?.label ?? "")”?",
            confirmTitle: "Delete Host",
            message: "This can’t be undone.",
            isPresented: $showDeleteConfirmation,
            onConfirm: confirmDeleteHost
        )
        .sheetDestructiveAlert(
            title: "Reset Trusted Host Key?",
            confirmTitle: "Reset",
            message: "The next connection trusts whichever key the host presents. Reset only if you changed the host yourself.",
            isPresented: $showTrustResetConfirmation,
            onConfirm: resetTrustedHostKey
        )
        .alert(
            "Couldn’t Save Host",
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
            Button("Save Anyway") {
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
    }

    private var trustedHostKeySection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "key.2.on.ring")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryText)
                    .frame(width: 18)

                Text("Trusted Host Key")
                    .foregroundStyle(AppTheme.primaryText)

                Spacer(minLength: 4)

                Group {
                    if let trustedFingerprint {
                        Text(trustedFingerprint)
                            .font(.caption.monospaced())
                    } else {
                        Text("Saved on first connection")
                            .font(.caption)
                    }
                }
                .foregroundStyle(AppTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .padding(.vertical, 4)
            .listRowBackground(AppTheme.sheetListRowBackground)

            if trustedFingerprint != nil {
                Button("Reset Trusted Host Key", role: .destructive) {
                    showTrustResetConfirmation = true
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

    private func resetTrustedHostKey() {
        guard let host = mode.existing else { return }
        trustedHostKeyStore.resetTrustedHostKey(hostID: host.id)
        refreshTrustedFingerprint()
    }

    private func confirmDeleteHost() {
        guard case .edit(let host) = mode else { return }
        if let credentialID = host.authentication.credentialID {
            try? passwordStore.deletePassword(for: credentialID)
        }
        hostStore.deleteHost(id: host.id)
        onFinished()
    }

    private var reachabilityStatusSection: some View {
        Section {
            if let liveConnectionMethod {
                statusRow(icon: liveConnectionMethod.symbolName, label: "Connected") {
                    Text(liveConnectionMethod.title)
                        .foregroundStyle(AppTheme.secondaryText)
                }
            } else {
                statusRow(icon: directReachability.symbolName, label: "Direct SSH") {
                    HostReachabilityLabel(state: directReachability)
                }

                if directReachability == .unreachable {
                    reachabilityActionsRow
                }
            }
        }
    }

    private func statusRow(
        icon: String,
        label: String,
        @ViewBuilder value: () -> some View
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(AppTheme.secondaryText)
                .frame(width: 18)

            Text(label)
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 4)

            value()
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
                        .foregroundStyle(AppTheme.secondaryText)
                    Text("Retry")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(AppTheme.primaryText)
                }
                .frame(maxWidth: .infinity, minHeight: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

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

    private var tailscaleSetupSection: some View {
        Section {
            HostInfoRow(
                icon: "point.3.connected.trianglepath.dotted",
                title: "Tailscale Address",
                subtitle: tailscaleReachabilityReminder
            )
        }
    }

    private var automaticReviewWarningsSection: some View {
        Section("Check Before Saving") {
            ForEach(automaticReviewWarnings, id: \.title) { warning in
                HostInfoRow(
                    icon: warning.icon,
                    title: warning.title,
                    subtitle: warning.subtitle
                )
            }
        }
    }

    private var manualKeySection: some View {
        Section {
            keyPickerContent
            if let selectedAuthorizedKeyLine {
                SSHPublicKeyExportView(publicKey: selectedAuthorizedKeyLine)
            }
        } footer: {
            if mode.isAdd, draft.setupMethod == .manual, selectedAuthorizedKeyLine != nil {
                Text("Add this public key to ~/.ssh/authorized_keys on the host before saving.")
            }
        }
    }

    private var oneTimePasswordKeySection: some View {
        Section {
            keyPickerContent
        } footer: {
            Text("Your password is used once to install this key, then deleted.")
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
                autocapitalization: .words,
                submitLabel: .next
            ) { focusedField = .address }

            fieldRow(
                icon: "network",
                label: "Host",
                placeholder: "IP or hostname",
                text: $draft.address,
                field: .address,
                keyboardType: .URL,
                submitLabel: .next
            ) { focusedField = .port }

            if let normalizedAddress = draft.addressChangedBySaving {
                HostInfoRow(icon: "textformat", title: "Saved As", subtitle: normalizedAddress)
            }

            fieldRow(
                icon: "point.3.connected.trianglepath.dotted",
                label: "Port",
                placeholder: "22",
                text: $draft.portText,
                field: .port,
                keyboardType: .numberPad,
                submitLabel: .next
            ) { focusedField = .username }

            fieldRow(
                icon: "person",
                label: "User",
                placeholder: "SSH username",
                text: $draft.username,
                field: .username,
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
                    placeholder: storedPasswordAvailable ? "Saved" : "SSH password",
                    text: $draft.password,
                    field: .password,
                    onSubmit: commitSave
                )
            }
        } footer: {
            if let portProblem = draft.portProblem {
                Text(portProblem)
                    .foregroundStyle(.red)
            }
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

                    Text("Create SSH Key")
                        .foregroundStyle(AppTheme.primaryText)

                    Spacer(minLength: 4)

                    SheetDisclosureChevron()
                }
                .padding(.vertical, 4)
                .contentShape(.rect)
            }
            .listRowBackground(AppTheme.sheetListRowBackground)
        } else {
            SheetPickerRow(icon: "key", label: "SSH Key", selection: selectedKeyPickerSelection) {
                ForEach(availableKeys) { key in
                    Text(key.name).tag(HostKeyPickerSelection.existing(key.id))
                }

                Label("Add New Key…", systemImage: "plus")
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

    private func fieldRow(
        icon: String,
        label: String,
        placeholder: String,
        text: Binding<String>,
        field: FormField,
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
        guard case .unreachable = failure, draft.isUsingSuggestedTailscaleAddress else {
            return failure.guidance.message
        }
        return "\(failure.guidance.message)\n\n\(tailscaleReachabilityReminder)"
    }

    private func retryReachability() {
        guard let host = mode.existing else { return }
        reachabilityMonitor.forceRefresh(hostID: host.id)
    }

    private var automaticReviewWarnings: [(icon: String, title: String, subtitle: String)] {
        guard draft.setupMethod == .automaticReview else { return [] }

        var warnings: [(icon: String, title: String, subtitle: String)] = []
        if draft.detectedUsernameSuspicious == true || draft.detectedUsernameSource == .envUser {
            warnings.append((
                icon: "person",
                title: "Is the user right?",
                subtitle: "The host couldn’t report its username reliably."
            ))
        }

        if let candidate = draft.selectedPairingCandidate,
           AgenTTYPairingHostCandidateRanking.isLowConfidence(kind: candidate.kind) {
            warnings.append((
                icon: "network",
                title: "This address may be local only",
                subtitle: "It may not work when this device is on another network."
            ))
        }

        if draft.continuedWithoutVerifiedConnection {
            warnings.append((
                icon: "antenna.radiowaves.left.and.right.slash",
                title: "The connection isn’t verified",
                subtitle: "The key is installed, but no test connection has succeeded."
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
