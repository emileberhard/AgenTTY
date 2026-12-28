import SwiftUI
import UIKit

@safe
private struct RecoverySuggestionsSection: View {
    let suggestions: [AgenTTYSSHRecoverySuggestion]

    var body: some View {
        if !suggestions.isEmpty {
            Section("Try This") {
                ForEach(suggestions, id: \.self) { suggestion in
                    HostInfoRow(
                        icon: suggestion.icon,
                        title: suggestion.title,
                        subtitle: suggestion.subtitle
                    )
                }
            }
        }
    }
}

@safe
struct HostReachabilityTroubleshootingView: View {
    let message: String?
    let suggestions: [AgenTTYSSHRecoverySuggestion]

    var body: some View {
        List {
            if let message {
                Section {
                    Text(message)
                        .foregroundStyle(AppTheme.primaryText)
                        .textSelection(.enabled)
                        .listRowBackground(AppTheme.sheetListRowBackground)
                }
            }

            RecoverySuggestionsSection(suggestions: suggestions)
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
    @State private var status: VerificationStatus
    @FocusState private var focusedField: FormField?

    private enum FormField: Hashable {
        case address
        case port
        case username
    }

    private enum VerificationStatus {
        case failed(AgenTTYSSHRecoveryDescription)
        case succeeded

        static func failure(outcome: AgenTTYSSHTerminationOutcome?) -> Self {
            guard let outcome else { return .failure(message: "The test connection didn’t reach a terminal.") }
            return .failed(AgenTTYSSHRecoveryGuidance.guidance(for: outcome))
        }

        static func failure(message: String) -> Self {
            .failed(AgenTTYSSHRecoveryDescription(title: "Connection Failed", message: message, suggestions: []))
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
        _status = State(initialValue: .failure(outcome: draft.automaticVerificationFailureOutcome))
    }

    private var canRetry: Bool {
        !isTesting && draft.isAddressValid && draft.isPortValid && draft.isUsernameValid
    }

    private var canUseNextSuggestion: Bool {
        draft.pairingHostCandidates.count > 1 && !isTesting
    }

    var body: some View {
        List {
            Section {
                switch status {
                case .failed(let failure):
                    statusRow(
                        icon: "exclamationmark.triangle",
                        tint: .orange,
                        title: failure.title,
                        subtitle: failure.message
                    )
                case .succeeded:
                    statusRow(
                        icon: "checkmark.circle",
                        tint: .green,
                        title: "Connection Works",
                        subtitle: nil
                    )
                }
            }

            Section {
                SheetFormFieldRow(
                    icon: "network",
                    label: "Host",
                    placeholder: "IP or hostname",
                    text: $draft.address,
                    field: .address,
                    focusedField: $focusedField,
                    keyboardType: .URL,
                    submitLabel: .next,
                    onSubmit: { focusedField = .port }
                )

                if let normalizedAddress = draft.addressChangedBySaving {
                    HostInfoRow(icon: "textformat", title: "Saved As", subtitle: normalizedAddress)
                }

                SheetFormFieldRow(
                    icon: "point.3.connected.trianglepath.dotted",
                    label: "Port",
                    placeholder: "22",
                    text: $draft.portText,
                    field: .port,
                    focusedField: $focusedField,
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
                    submitLabel: .go,
                    onSubmit: { retryCurrentValues() }
                )
            } footer: {
                if let portProblem = draft.portProblem {
                    Text(portProblem)
                        .foregroundStyle(.red)
                }
            }

            if case .failed(let failure) = status {
                RecoverySuggestionsSection(suggestions: failure.suggestions)
            }
        }
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .disabled(isTesting)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("Test Connection")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                switch status {
                case .failed:
                    Button {
                        retryCurrentValues()
                    } label: {
                        tryAgainLabel
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(!canRetry)

                    HStack(spacing: 10) {
                        if canUseNextSuggestion {
                            Button {
                                useNextSuggestion()
                            } label: {
                                Text("Try Next Address")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                            }
                        }

                        Button {
                            continueToReview(verified: false)
                        } label: {
                            Text("Skip Test")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .disabled(isTesting)
                    }
                    .buttonStyle(.glass)
                case .succeeded:
                    Button {
                        continueToReview(verified: true)
                    } label: {
                        Text("Continue")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(isTesting)

                    Button {
                        retryCurrentValues()
                    } label: {
                        tryAgainLabel
                    }
                    .buttonStyle(.glass)
                    .disabled(!canRetry)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }

    private var tryAgainLabel: some View {
        HStack(spacing: 8) {
            if isTesting {
                ProgressView()
                    .controlSize(.small)
            }
            Text(isTesting ? "Testing…" : "Try Again")
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }

    private func statusRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String?
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .foregroundStyle(AppTheme.primaryText)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                }
            }

            Spacer(minLength: 4)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func retryCurrentValues() {
        guard canRetry else { return }
        guard let selectedKeyID = draft.selectedKeyID else {
            status = .failure(message: "The SSH key isn’t available on this device.")
            return
        }
        guard let hostDraft = draft.makeHostDraft(authentication: .key(selectedKeyID)) else {
            return
        }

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
                case .failed(let outcome):
                    status = .failure(outcome: outcome)
                    draft.automaticVerificationFailureOutcome = outcome
                }
            } catch {
                status = .failure(message: error.localizedDescription)
                draft.automaticVerificationFailureOutcome = nil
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
