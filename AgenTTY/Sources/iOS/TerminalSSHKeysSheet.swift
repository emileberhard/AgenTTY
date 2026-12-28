import SwiftUI

private enum SSHKeysRoute: Hashable {
    case add
    case edit(AgenTTYSSHKey)
}

private enum SSHKeyCreationMethod: String, CaseIterable {
    case generate
    case `import`

    var label: String {
        switch self {
        case .generate: "Generate"
        case .import: "Import"
        }
    }
}

private struct SSHKeyFormDraft {
    var name = ""
    var creationMethod: SSHKeyCreationMethod = .generate
    var importedKeyText = ""
    var importedKeyPassphrase = ""

    var normalizedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isNameValid: Bool {
        !normalizedName.isEmpty
    }

    var isImportTextValid: Bool {
        !importedKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init() {}

    init(from key: AgenTTYSSHKey) {
        name = key.name
    }
}

private typealias SSHKeyDetailMode = SheetDetailMode<AgenTTYSSHKey>

@safe
struct TerminalSSHKeysSheet: View {
    @Environment(AgenTTYSSHKeyStore.self) private var keyStore

    let analyticsClient: AgenTTYAnalyticsClient?
    let startsInAddMode: Bool
    let onAddKeyCreated: ((UUID) -> Void)?

    @State private var nav = SheetNavigationCoordinator<SSHKeysRoute>()
    @State private var hasAppliedInitialAddRoute = false

    init(
        analyticsClient: AgenTTYAnalyticsClient? = nil,
        startsInAddMode: Bool = false,
        onAddKeyCreated: ((UUID) -> Void)? = nil
    ) {
        self.analyticsClient = analyticsClient
        self.startsInAddMode = startsInAddMode
        self.onAddKeyCreated = onAddKeyCreated
    }

    var body: some View {
        @Bindable var nav = nav
        NavigationStack(path: $nav.path) {
            keyList
                .navigationTitle("Keys")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Add", systemImage: "plus") {
                            nav.navigate(to: .add)
                        }
                    }
                }
                .navigationDestination(for: SSHKeysRoute.self) { route in
                    switch route {
                    case .add:
                        SSHKeyDetailView(
                            mode: .add,
                            analyticsClient: analyticsClient,
                            onAddKeyCreated: onAddKeyCreated
                        )
                    case .edit(let key):
                        SSHKeyDetailView(
                            mode: .edit(key),
                            analyticsClient: analyticsClient
                        )
                    }
                }
        }
        .presentationDetents([.medium, .large], selection: $nav.selectedDetent)
        .sheetDetailNavigation(nav)
        .onAppear {
            guard startsInAddMode, !hasAppliedInitialAddRoute else { return }
            hasAppliedInitialAddRoute = true
            nav.navigate(to: .add)
        }
    }

    @ViewBuilder
    private var keyList: some View {
        if keyStore.keys.isEmpty {
            ContentUnavailableView {
                Label("No Keys", systemImage: "key.fill")
            } actions: {
                Button("Add Key") { nav.navigate(to: .add) }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            let usableKeyIDs = keyStore.usableKeyIDs
            List {
                Section {
                    ForEach(keyStore.keys) { sshKey in
                        Button { nav.navigate(to: .edit(sshKey)) } label: {
                            SSHKeyCardRow(sshKey: sshKey, hasMaterial: usableKeyIDs.contains(sshKey.id))
                        }
                        .listRowBackground(AppTheme.sheetListRowBackground)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .containerBackground(.clear, for: .navigation)
        }
    }
}

@safe
private struct SSHKeyCardRow: View {
    let sshKey: AgenTTYSSHKey
    let hasMaterial: Bool

    var body: some View {
        HStack(spacing: 14) {
            SheetIconTile(systemName: "key.fill", tint: hasMaterial ? .orange : .gray)

            VStack(alignment: .leading, spacing: 3) {
                Text(sshKey.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)

                if hasMaterial {
                    Text(sshKey.keyType.displayName)
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                } else {
                    Text("Private key isn’t on this device")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SheetDisclosureChevron()
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }
}

@safe
private struct SSHKeyDetailView: View {
    @Environment(AgenTTYSSHKeyStore.self) private var keyStore
    @Environment(AgenTTYHostStore.self) private var hostStore
    @Environment(\.dismiss) private var dismiss

    let mode: SSHKeyDetailMode

    @State private var draft: SSHKeyFormDraft
    @FocusState private var focusedField: FormField?
    @State private var showDeleteConfirmation = false
    @State private var errorMessage: String?
    @State private var deletionBlockedMessage: String?
    let analyticsClient: AgenTTYAnalyticsClient?
    let onAddKeyCreated: ((UUID) -> Void)?

    private enum FormField: Hashable {
        case name
        case passphrase
    }

    init(
        mode: SSHKeyDetailMode,
        analyticsClient: AgenTTYAnalyticsClient? = nil,
        onAddKeyCreated: ((UUID) -> Void)? = nil
    ) {
        self.mode = mode
        self.analyticsClient = analyticsClient
        self.onAddKeyCreated = onAddKeyCreated
        switch mode {
        case .add:
            _draft = State(initialValue: SSHKeyFormDraft())
        case .edit(let key):
            _draft = State(initialValue: SSHKeyFormDraft(from: key))
        }
    }

    private var canSave: Bool {
        guard draft.isNameValid else { return false }

        switch mode {
        case .add:
            switch draft.creationMethod {
            case .generate:
                return true
            case .import:
                return draft.isImportTextValid
            }
        case .edit:
            return true
        }
    }

    var body: some View {
        List {
            Section {
                SheetFormFieldRow(
                    icon: "tag",
                    label: "Name",
                    placeholder: "Key name",
                    text: $draft.name,
                    field: FormField.name,
                    focusedField: $focusedField,
                    autocapitalization: .words,
                    submitLabel: .done,
                    onSubmit: { commitSave() }
                )
            }

            if mode.isAdd {
                Section {
                    Picker("Method", selection: $draft.creationMethod) {
                        ForEach(SSHKeyCreationMethod.allCases, id: \.self) { method in
                            Text(method.label).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(AppTheme.sheetListRowBackground)

                    if draft.creationMethod == .import {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Paste private key")
                                .font(.caption)
                                .foregroundStyle(AppTheme.secondaryText)
                            TextEditor(text: $draft.importedKeyText)
                                .font(.caption.monospaced())
                                .frame(minHeight: 130)
                                .scrollContentBackground(.hidden)
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(AppTheme.sheetListRowBackground)

                        passphraseRow
                    }
                }
            } else if let existingKey = mode.existing {
                Section {
                    SSHPublicKeyExportView(publicKey: existingKey.authorizedKeyLine)
                } header: {
                    Text("Public Key")
                }

                Section {
                    detailRow(icon: "cpu", label: "Type", value: existingKey.keyType.displayName)
                    detailRow(icon: "number", label: "Fingerprint", value: existingKey.publicKeyFingerprint, monospaced: true)
                    detailRow(icon: "calendar", label: "Created", value: existingKey.createdAt.formatted(date: .abbreviated, time: .shortened))
                    detailRow(icon: "shippingbox", label: "Source", value: existingKey.source.displayName)
                }

                Section {
                    SheetDestructiveActionButton { attemptDelete() }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listSectionSpacing(24)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle(mode.isAdd ? "New Key" : (draft.name.isEmpty ? "Edit Key" : draft.name))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(mode.isAdd ? draft.creationMethod.label : "Save") { commitSave() }
                    .disabled(!canSave)
            }
        }
        .onAppear {
            if mode.isAdd {
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    focusedField = .name
                }
            }
        }
        .sheetDestructiveAlert(
            title: "Delete “\(mode.existing?.name ?? "")”?",
            confirmTitle: "Delete Key",
            message: "Hosts that trust only this key will stop accepting this device. This can’t be undone.",
            isPresented: $showDeleteConfirmation,
            onConfirm: confirmDeleteKey
        )
        .alert("Key Error", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
        .alert("Key In Use", isPresented: Binding(
            get: { deletionBlockedMessage != nil },
            set: { if !$0 { deletionBlockedMessage = nil } }
        )) {
            Button("OK", role: .cancel) { deletionBlockedMessage = nil }
        } message: {
            Text(deletionBlockedMessage ?? "")
        }
    }

    private var passphraseRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(
                    focusedField == .passphrase ? AppTheme.primaryText : AppTheme.secondaryText
                )
                .frame(width: 18)

            Text("Passphrase")
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 4)

            SecureField("Encrypted keys only", text: $draft.importedKeyPassphrase)
                .multilineTextAlignment(.trailing)
                .textContentType(.password)
                .focused($focusedField, equals: .passphrase)
                .submitLabel(.done)
                .onSubmit { commitSave() }
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func detailRow(icon: String, label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(AppTheme.secondaryText)
                .frame(width: 18)

            Text(label)
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 4)

            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(AppTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 4)
        .listRowBackground(AppTheme.sheetListRowBackground)
    }

    private func attemptDelete() {
        guard case .edit(let key) = mode else { return }
        let dependentHosts = hostStore.hosts.filter { $0.authentication.keyID == key.id }

        guard dependentHosts.isEmpty else {
            let hostNames = dependentHosts.map(\.label).joined(separator: ", ")
            deletionBlockedMessage = "Choose another key for \(hostNames) first."
            return
        }

        showDeleteConfirmation = true
    }

    private func confirmDeleteKey() {
        guard case .edit(let key) = mode else { return }
        let deleteResult = keyStore.deleteKey(id: key.id)
        switch deleteResult {
        case .success:
            dismiss()
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private func commitSave() {
        guard canSave else { return }

        switch mode {
        case .add:
            let createResult: Result<UUID, AgenTTYSSHKeyStoreError>
            switch draft.creationMethod {
            case .generate:
                recordKeyMaterialEvent(
                    operation: .generate,
                    stage: .attempted,
                    keyType: .ed25519
                )
                createResult = keyStore.addGeneratedKey(name: draft.normalizedName, keyType: .ed25519)
            case .import:
                recordKeyMaterialEvent(operation: .import, stage: .attempted)
                createResult = keyStore.addImportedKey(
                    name: draft.normalizedName,
                    privateKeyText: draft.importedKeyText,
                    passphrase: draft.importedKeyPassphrase.isEmpty ? nil : draft.importedKeyPassphrase
                )
            }

            switch createResult {
            case .success(let keyID):
                recordKeyMaterialEvent(
                    operation: draft.creationMethod == .generate ? .generate : .import,
                    stage: .succeeded,
                    keyType: draft.creationMethod == .generate ? .ed25519 : nil
                )
                if let onAddKeyCreated {
                    onAddKeyCreated(keyID)
                } else {
                    dismiss()
                }
            case .failure(let error):
                recordKeyMaterialEvent(
                    operation: draft.creationMethod == .generate ? .generate : .import,
                    stage: .failed,
                    keyType: draft.creationMethod == .generate ? .ed25519 : nil,
                    failureReason: error.analyticsFailureReason,
                    failureDetail: error.localizedDescription
                )
                errorMessage = error.localizedDescription
            }

        case .edit(let key):
            guard keyStore.updateKeyName(id: key.id, name: draft.normalizedName) else {
                errorMessage = "The key couldn’t be renamed."
                return
            }
            dismiss()
        }
    }

    private func recordKeyMaterialEvent(
        operation: AgenTTYAnalyticsKeyMaterialOperation,
        stage: AgenTTYAnalyticsKeyMaterialStage,
        keyType: SSHKeyType? = nil,
        failureReason: AgenTTYAnalyticsKeyMaterialFailureReason? = nil,
        failureDetail: String? = nil
    ) {
        guard let analyticsClient else { return }
        Task {
            await analyticsClient.recordKeyMaterial(
                AgenTTYAnalyticsKeyMaterialEvent(
                    operation: operation,
                    stage: stage,
                    keyType: keyType,
                    failureReason: failureReason,
                    failureDetail: failureDetail
                )
            )
        }
    }
}

private extension AgenTTYSSHKeyStoreError {
    var analyticsFailureReason: AgenTTYAnalyticsKeyMaterialFailureReason {
        switch self {
        case .invalidName, .keyNotFound:
            .internalError
        case .generationOnlySupportsEd25519:
            .unsupportedPrivateKeyType
        case .keyMaterialFailure(let error):
            error.analyticsFailureReason
        }
    }
}

private extension AgenTTYSSHKeyMaterialError {
    var analyticsFailureReason: AgenTTYAnalyticsKeyMaterialFailureReason {
        switch self {
        case .rsaKeyTooSmall:
            .rsaUnsupported
        // The relay validates this enum strictly, so passphrase/cipher failures reuse the
        // existing encrypted-key bucket rather than introducing an unknown reason string.
        case .encryptedPrivateKeyNotSupported,
             .privateKeyPassphraseRequired,
             .privateKeyPassphraseIncorrect,
             .unsupportedPrivateKeyCipher:
            .encryptedPrivateKeyUnsupported
        case .unsupportedPrivateKeyFormat:
            .unsupportedPrivateKeyFormat
        case .invalidPrivateKeyFormat:
            .invalidPrivateKeyFormat
        case .unsupportedPrivateKeyType:
            .unsupportedPrivateKeyType
        case .keychainStoreFailed:
            .keychainStoreFailed
        case .bootstrapSeedKeyMaterialUnavailable,
             .invalidBootstrapSeedKeyMaterial,
             .keyMaterialNotFound,
             .keyMaterialCorrupt,
             .keychainReadFailed,
             .keychainDeleteFailed,
             .internalError:
            .internalError
        }
    }
}
