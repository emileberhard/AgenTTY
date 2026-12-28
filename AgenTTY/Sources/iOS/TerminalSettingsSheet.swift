import SwiftUI

@safe
struct TerminalSettingsSheet: View {
    @AppStorage(TerminalFontSizeSetting.storageKey, store: AgenTTYSharedDefaults.store)
    private var terminalFontSize: Double = TerminalFontSizeSetting.defaultValue
    @AppStorage(KeyboardEncodingMode.storageKey, store: AgenTTYSharedDefaults.store)
    private var keyboardEncodingModeRawValue: String = KeyboardEncodingMode.defaultValue.rawValue
    @AppStorage(KeyboardInputMode.storageKey, store: AgenTTYSharedDefaults.store)
    private var keyboardInputModeRawValue: String = KeyboardInputMode.defaultValue.rawValue
    @AppStorage(NewShellWorkingDirectorySetting.storageKey, store: AgenTTYSharedDefaults.store)
    private var reuseRightmostWorkingDirectoryForNewShells: Bool = NewShellWorkingDirectorySetting.defaultValue
    @AppStorage(AgenTTYFeatureFlags.shellTitleAIStorageKey, store: AgenTTYSharedDefaults.store)
    private var shellTitleAIEnabled: Bool = true
    @AppStorage(AgenTTYFeatureFlags.dictationAIStorageKey, store: AgenTTYSharedDefaults.store)
    private var enhancedDictationEnabled: Bool = true
    @AppStorage(AgenTTYDictation.modelStorageKey, store: AgenTTYSharedDefaults.store)
    private var dictationModelRawValue: String?
    @State private var dictationLibrary = AgenTTYDictationLibrary.shared
    @State private var navigation = SheetNavigationCoordinator<SettingsRoute>()

    private enum SettingsRoute: Hashable {
        case acknowledgements
    }

    private var modelSelectionAvailableInCurrentFlavor: Bool {
        AgenTTYDictation.modelSelectionAvailableInCurrentFlavor
    }

    private var selectedDictationModel: AgenTTYDictation.Model? {
        if let profile = dictationLibrary.profile,
           let model = AgenTTYDictation.Model.allCases.first(where: { $0.libraryIdentifier == profile.preferredModel }) {
            return model
        }
        guard let dictationModelRawValue else {
            return nil
        }
        return AgenTTYDictation.Model(rawValue: dictationModelRawValue)
    }

    private func selectDictationModel(_ model: AgenTTYDictation.Model) {
        if dictationLibrary.profile != nil { dictationLibrary.setPreferredModel(model) }
        else { dictationModelRawValue = model.rawValue }
    }

    private var dictationProviderSubtitle: String? {
        guard selectedDictationModel != nil else {
            return "Choose a provider"
        }
        return AgenTTYDictation.routerConfigured ? nil : "No llm-router key in this build"
    }

    private var dictationModelSubtitle: String? {
        switch selectedDictationModel?.capture {
        case .streaming: "Transcribes while you speak"
        case .batch: "Transcribes after you stop"
        case nil: nil
        }
    }

    private var selectedKeyboardEncodingMode: KeyboardEncodingMode {
        KeyboardEncodingMode(rawValue: keyboardEncodingModeRawValue) ?? .defaultValue
    }

    private var selectedDictationProvider: Binding<AgenTTYDictation.Provider?> {
        Binding(
            get: { selectedDictationModel?.provider },
            set: { provider in
                if let model = provider?.models.first { selectDictationModel(model) }
            }
        )
    }

    private var newShellWorkingDirectorySubtitle: String {
        if reuseRightmostWorkingDirectoryForNewShells {
            return "New shells start in the last shell’s folder"
        }
        return "New shells start in your home folder"
    }

    var body: some View {
        @Bindable var navigation = navigation
        NavigationStack(path: $navigation.path) {
            List {
                Section {
                    TerminalSettingsRow(
                        icon: "textformat.size",
                        iconTint: .blue,
                        title: "Font Size"
                    ) {
                        HStack(spacing: 12) {
                            FontSizeStepButton(
                                systemName: "minus",
                                label: "Decrease Font Size",
                                enabled: TerminalFontSizeSetting.canDecrement(terminalFontSize)
                            ) {
                                terminalFontSize = TerminalFontSizeSetting.decrement(terminalFontSize)
                            }

                            FontSizeSlider(value: $terminalFontSize)
                                .frame(minWidth: 100)

                            FontSizeStepButton(
                                systemName: "plus",
                                label: "Increase Font Size",
                                enabled: TerminalFontSizeSetting.canIncrement(terminalFontSize)
                            ) {
                                terminalFontSize = TerminalFontSizeSetting.increment(terminalFontSize)
                            }
                        }
                        .sensoryFeedback(.selection, trigger: terminalFontSize)
                    }

                    TerminalSettingsRow(
                        icon: "keyboard",
                        iconTint: .teal,
                        title: "Keyboard"
                    ) {
                        settingsPicker("Keyboard", selection: $keyboardInputModeRawValue) {
                            ForEach(KeyboardInputMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode.rawValue)
                            }
                        }
                    }

                    TerminalSettingsRow(
                        icon: "command",
                        iconTint: .teal,
                        title: "Key Handling",
                        subtitle: selectedKeyboardEncodingMode.subtitle
                    ) {
                        settingsPicker("Key Handling", selection: $keyboardEncodingModeRawValue) {
                            ForEach(KeyboardEncodingMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode.rawValue)
                            }
                        }
                    }

                    settingsToggle(
                        icon: "folder.badge.plus",
                        iconTint: .orange,
                        title: "Reuse Working Folder",
                        subtitle: newShellWorkingDirectorySubtitle,
                        isOn: $reuseRightmostWorkingDirectoryForNewShells
                    )

                    if AgenTTYFeatureFlags.shellTitleAIAvailableInCurrentFlavor {
                        settingsToggle(
                            icon: "text.quote",
                            iconTint: .indigo,
                            title: "Shell Titles",
                            subtitle: "Gemini names each shell from its contents",
                            isOn: $shellTitleAIEnabled
                        )
                    }
                }
                .listRowBackground(AppTheme.sheetListRowBackground)

                Section {
                    settingsToggle(
                        icon: "waveform",
                        iconTint: .purple,
                        title: "Dictation",
                        subtitle: "Speech is transcribed in the cloud",
                        isOn: $enhancedDictationEnabled
                    )

                    if modelSelectionAvailableInCurrentFlavor && enhancedDictationEnabled {
                        TerminalSettingsRow(
                            icon: "server.rack",
                            iconTint: .purple,
                            title: "Provider",
                            subtitle: dictationProviderSubtitle,
                            subtitleColor: .red
                        ) {
                            settingsPicker("Provider", selection: selectedDictationProvider) {
                                if selectedDictationModel == nil {
                                    Text("None").tag(AgenTTYDictation.Provider?.none)
                                }
                                ForEach(AgenTTYDictation.Provider.allCases, id: \.self) { provider in
                                    Text(provider.displayName).tag(AgenTTYDictation.Provider?.some(provider))
                                }
                            }
                            .disabled(dictationLibrary.isSavingSettings)
                        }

                        if let selectedDictationModel {
                            TerminalSettingsRow(
                                icon: "waveform.badge.mic",
                                iconTint: .purple,
                                title: "Model",
                                subtitle: dictationModelSubtitle
                            ) {
                                settingsPicker(
                                    "Model",
                                    selection: Binding(
                                        get: { selectedDictationModel },
                                        set: { selectDictationModel($0) }
                                    )
                                ) {
                                    ForEach(selectedDictationModel.provider.models, id: \.self) { model in
                                        Text(model.displayName).tag(model)
                                    }
                                }
                                .disabled(dictationLibrary.isSavingSettings)
                            }
                        }
                    }

                    if let profile = dictationLibrary.profile {
                        settingsToggle(
                            icon: "icloud",
                            iconTint: .purple,
                            title: "Sync Dictations Between Apps",
                            isOn: Binding(
                                get: { profile.archiveEnabled },
                                set: { dictationLibrary.setArchiveEnabled($0) }
                            )
                        )
                        .disabled(dictationLibrary.isSavingSettings)
                    }
                }
                .listRowBackground(AppTheme.sheetListRowBackground)

                Section {
                    Button {
                        navigation.navigate(to: .acknowledgements)
                    } label: {
                        TerminalSettingsRow(
                            icon: "doc.text",
                            iconTint: .gray,
                            title: "Acknowledgements"
                        ) {
                            SheetDisclosureChevron()
                        }
                        .contentShape(.rect)
                    }
                }
                .listRowBackground(AppTheme.sheetListRowBackground)
            }
            .navigationDestination(for: SettingsRoute.self) { route in
                switch route {
                case .acknowledgements: AgenTTYAcknowledgementsView()
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .containerBackground(.clear, for: .navigation)
            .task { await dictationLibrary.refreshProfile() }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .overlayPreferenceValue(FontSizeThumbPreferenceKey.self) { data in
                GeometryReader { proxy in
                    if let data, let anchor = data.trackAnchor {
                        let trackRect = proxy[anchor]
                        Text("\(TerminalFontSizeSetting.formattedValue(data.value)) pt")
                            .font(.system(size: 16, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                Capsule()
                                    .fill(.ultraThinMaterial)
                                    .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
                            )
                            .position(x: trackRect.minX + data.currentX + data.thumbWidth / 2, y: trackRect.midY - 44)
                            .scaleEffect(data.isDragging ? 1.0 : 0.6, anchor: .bottom)
                            .opacity(data.isDragging ? 1 : 0)
                            .animation(.interpolatingSpring(stiffness: 300, damping: 25), value: data.isDragging)
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .presentationDetents([.medium, .large], selection: $navigation.selectedDetent)
        .sheetDetailNavigation(navigation)
    }
}

@MainActor
private func settingsPicker(
    _ title: String,
    selection: Binding<some Hashable>,
    @ViewBuilder content: () -> some View
) -> some View {
    Picker(title, selection: selection, content: content)
        .pickerStyle(.menu)
        .labelsHidden()
        .tint(AppTheme.secondaryText)
        .fixedSize()
}

@MainActor
private func settingsToggle(
    icon: String,
    iconTint: Color,
    title: String,
    subtitle: String? = nil,
    isOn: Binding<Bool>
) -> some View {
    TerminalSettingsRow(icon: icon, iconTint: iconTint, title: title, subtitle: subtitle) {
        Toggle(title, isOn: isOn)
            .labelsHidden()
    }
}

private let fontSizeControlHeight: CGFloat = 28

@safe
private struct FontSizeStepButton: View {
    let systemName: String
    let label: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color.primary)
                .frame(width: fontSizeControlHeight, height: fontSizeControlHeight)
                .background(Color.secondary.opacity(0.12), in: Circle())
                .overlay(Circle().stroke(AppTheme.primaryText.opacity(0.3), lineWidth: 1))
                .contentShape(Circle().inset(by: -6))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .buttonRepeatBehavior(.enabled)
        .opacity(enabled ? 1 : 0.3)
        .animation(.easeOut(duration: 0.15), value: enabled)
    }
}

@safe
private struct FontSizeThumbData {
    var trackAnchor: Anchor<CGRect>?
    var isDragging: Bool
    var value: Double
    var currentX: CGFloat
    var thumbWidth: CGFloat
}

@safe
private struct FontSizeThumbPreferenceKey: PreferenceKey {
    static let defaultValue: FontSizeThumbData? = nil
    static func reduce(value: inout FontSizeThumbData?, nextValue: () -> FontSizeThumbData?) {
        value = nextValue() ?? value
    }
}

@safe
private struct FontSizeSlider: View {
    @Binding var value: Double
    @State private var isDragging = false
    @State private var dragX: CGFloat? = nil

    var body: some View {
        GeometryReader { geo in
            let trackWidth = geo.size.width
            let thumbWidth: CGFloat = 58
            let thumbHeight: CGFloat = fontSizeControlHeight
            let availableWidth = max(0, trackWidth - thumbWidth)
            
            let range = TerminalFontSizeSetting.maximumValue - TerminalFontSizeSetting.minimumValue
            let percentage = (value - TerminalFontSizeSetting.minimumValue) / range
            
            let currentX: CGFloat = dragX ?? (CGFloat(percentage) * availableWidth)
            
            ZStack(alignment: .leading) {
                // Track Background
                Capsule()
                    .fill(Color.secondary.opacity(0.2))
                    .frame(height: 5)
                
                // Track Fill
                Capsule()
                    .fill(Color.blue)
                    .frame(width: currentX + thumbWidth / 2, height: 5)
                
                // Thumb
                Text(TerminalFontSizeSetting.formattedValue(value))
                    .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.primary)
                    .fixedSize()
                    .opacity(isDragging ? 0 : 1)
                    .scaleEffect(isDragging ? 0.6 : 1.0)
                    .frame(width: thumbWidth, height: thumbHeight)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(AppTheme.primaryText.opacity(0.3), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                .offset(x: currentX)
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            if !isDragging {
                                isDragging = true
                            }
                            let clampedX = min(max(gesture.location.x - thumbWidth / 2, 0), availableWidth)
                            dragX = clampedX
                            
                            let newPercentage = clampedX / availableWidth
                            let rawValue = TerminalFontSizeSetting.minimumValue + newPercentage * range
                            let stepped = round(rawValue / TerminalFontSizeSetting.stepValue) * TerminalFontSizeSetting.stepValue
                            value = min(max(stepped, TerminalFontSizeSetting.minimumValue), TerminalFontSizeSetting.maximumValue)
                        }
                        .onEnded { _ in
                            isDragging = false
                            dragX = nil
                        }
                )
            }
            .anchorPreference(key: FontSizeThumbPreferenceKey.self, value: .bounds) { anchor in
                FontSizeThumbData(trackAnchor: anchor, isDragging: isDragging, value: value, currentX: currentX, thumbWidth: thumbWidth)
            }
            .frame(height: thumbHeight)
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 36)
        .accessibilityElement()
        .accessibilityLabel("Font Size")
        .accessibilityValue("\(TerminalFontSizeSetting.formattedValue(value)) points")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = TerminalFontSizeSetting.increment(value)
            case .decrement: value = TerminalFontSizeSetting.decrement(value)
            @unknown default: break
            }
        }
        .animation(.interpolatingSpring(stiffness: 300, damping: 25), value: isDragging)
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.8), trigger: isDragging)
    }
}

@safe
struct TerminalSettingsRow<TrailingContent: View>: View {
    let icon: String
    let iconTint: Color
    let title: String
    var subtitle: String? = nil
    var subtitleColor: Color = .secondary
    @ViewBuilder let trailingContent: () -> TrailingContent

    var body: some View {
        HStack(spacing: 14) {
            SheetIconTile(systemName: icon, tint: iconTint)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(subtitleColor)
                }
            }

            Spacer(minLength: 8)

            trailingContent()
        }
        .frame(minHeight: 36)
        .padding(.vertical, 2)
    }
}
