import SwiftUI
import UIKit

@safe
struct HostReachabilityTroubleshootingGuidanceSection: View {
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
struct HostReachabilityTroubleshootingView: View {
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
