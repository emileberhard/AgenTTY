import SwiftUI

@safe
struct TerminalThemesSheet: View {
    let applyTheme: (String) -> Bool
    @Environment(AppThemeToken.self) private var themeToken

    @AppStorage(AgenTTYThemeSelection.storageKey, store: AgenTTYSharedDefaults.store)
    private var persistedThemeName: String = AgenTTYThemeSelection.defaultThemeName

    @State private var previews: [String: ThemePreviewColors] = [:]
    @State private var themeApplyErrorMessage: String?

    var body: some View {
        let themeNonce = themeToken.nonce
        let preferredColorScheme = AppTheme.preferredColorScheme

        NavigationStack {
            List {
                if let themeApplyErrorMessage {
                    Section {
                        Text(themeApplyErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    .listRowBackground(Color.red.opacity(0.08))
                }

                Section {
                    ForEach(AgenTTYThemeSelection.curatedThemes) { theme in
                        Button {
                            applyThemeSelection(theme.name)
                        } label: {
                            ThemeCardRow(
                                theme: theme,
                                preview: previews[theme.name],
                                isSelected: theme.name == persistedThemeName,
                                themeNonce: themeNonce
                            )
                        }
                        .accessibilityAddTraits(theme.name == persistedThemeName ? .isSelected : [])
                        .listRowBackground(AppTheme.sheetListRowBackground)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Themes")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(preferredColorScheme)
        .task {
            previews = ThemePreviewColors.all
            let sanitizedPersistedThemeName = AgenTTYThemeSelection.persistedThemeName()
            if persistedThemeName != sanitizedPersistedThemeName {
                persistedThemeName = sanitizedPersistedThemeName
            }
        }
    }

    private func applyThemeSelection(_ themeName: String) {
        guard themeName != persistedThemeName else { return }
        if applyTheme(themeName) {
            persistedThemeName = themeName
            themeApplyErrorMessage = nil
            return
        }
        themeApplyErrorMessage = "That theme couldn’t be applied."
    }
}

// MARK: - Theme card row

@safe
private struct ThemeCardRow: View {
    let theme: AgenTTYThemeSelection.CuratedTheme
    let preview: ThemePreviewColors?
    let isSelected: Bool
    let themeNonce: Int

    var body: some View {
        let _ = themeNonce

        HStack(spacing: 14) {
            themeColorSwatch
                .frame(width: 44, height: 32)
                .clipShape(.rect(cornerRadius: 6))

            Text(theme.displayName)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 8)

            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.vertical, 6)
        .contentShape(.rect)
        .animation(.spring(duration: 0.3, bounce: 0.3), value: isSelected)
    }

    @ViewBuilder
    private var themeColorSwatch: some View {
        if let preview {
            ZStack {
                Rectangle().fill(preview.background)
                VStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(preview.foreground)
                        .frame(height: 3)
                        .padding(.horizontal, 4)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(preview.selectionBackground.opacity(0.7))
                        .frame(height: 3)
                        .padding(.horizontal, 6)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(preview.cursorColor.opacity(0.6))
                        .frame(height: 3)
                        .padding(.horizontal, 8)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(AppTheme.primaryText.opacity(0.2), lineWidth: 1)
            )
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(.quaternary)
        }
    }
}

// MARK: - Theme preview color parsing

private struct ThemePreviewColors {
    let background: Color
    let foreground: Color
    let selectionBackground: Color
    let cursorColor: Color

    static let all: [String: ThemePreviewColors] = {
        let themes = Bundle.main.bundleURL.appending(path: "ghostty/themes", directoryHint: .isDirectory)
        var previews: [String: ThemePreviewColors] = [:]
        for theme in AgenTTYThemeSelection.curatedThemes {
            guard let content = try? String(contentsOf: themes.appending(path: theme.name), encoding: .utf8) else {
                continue
            }
            previews[theme.name] = ThemePreviewColors(content: content)
        }
        return previews
    }()

    private init?(content: String) {
        let colors = GhosttyThemeFileParser.namedColors(in: content)
        guard let background = colors[GhosttyNamedColorKey.background.rawValue],
              let foreground = colors[GhosttyNamedColorKey.foreground.rawValue] else {
            return nil
        }
        self.background = background
        self.foreground = foreground
        selectionBackground = colors[GhosttyNamedColorKey.selectionBackground.rawValue] ?? foreground
        cursorColor = colors[GhosttyNamedColorKey.cursorColor.rawValue] ?? foreground
    }
}
