import SwiftUI

@safe
struct TerminalTipsSheet: View {
    var body: some View {
        NavigationStack {
            List {
                ForEach(TerminalTipsSection.all) { section in
                    Section(section.title) {
                        ForEach(section.tips) { tip in
                            TerminalTipRow(tip: tip, tint: section.tint)
                        }
                        .listRowBackground(AppTheme.sheetListRowBackground)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 4, for: .scrollContent)
            .containerBackground(.clear, for: .navigation)
            .navigationTitle("Tips & Tricks")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct TerminalTipsSection: Identifiable {
    let title: String
    let tint: Color
    let tips: [TerminalTip]

    var id: String { title }

    static let all: [TerminalTipsSection] = [
        TerminalTipsSection(
            title: "Move Around",
            tint: .indigo,
            tips: [
                TerminalTip(
                    icon: "arrow.left.arrow.right",
                    title: "Swipe the terminal to switch shells",
                    detail: "Swiping past the last shell opens a new one."
                ),
                TerminalTip(
                    icon: "space",
                    title: "Hold the space bar to see all shells",
                    detail: "Slide to one and release. Release on + for a new shell."
                ),
                TerminalTip(
                    icon: "server.rack",
                    title: "Swipe the host name to switch hosts",
                    detail: "Tap it instead to pick from a list."
                ),
            ]
        ),
        TerminalTipsSection(
            title: "Keyboard",
            tint: .purple,
            tips: [
                TerminalTip(
                    icon: "document.on.clipboard",
                    title: "Paste with Ctrl+V",
                    detail: "Copied images and files are uploaded to the host, and their paths are pasted. Needs Mac Shortcuts under Key Handling in Settings."
                ),
                TerminalTip(
                    icon: "command",
                    title: "Slide from a modifier to another key",
                    detail: "Release to send both. Slide Shift, Ctrl or Alt up to lock it."
                ),
                TerminalTip(
                    icon: "xmark",
                    title: "Close a shell with Ctrl+D",
                    detail: "In a running program it ends the input instead."
                ),
            ]
        ),
        TerminalTipsSection(
            title: "Touch",
            tint: .orange,
            tips: [
                TerminalTip(
                    icon: "arrow.up.and.down",
                    title: "Drag up or down to scroll",
                    detail: nil
                ),
                TerminalTip(
                    icon: "text.cursor",
                    title: "Long-press to copy or paste",
                    detail: nil
                ),
                TerminalTip(
                    icon: "link",
                    title: "Tap a link to open it",
                    detail: nil
                ),
            ]
        ),
    ]
}

private struct TerminalTip: Identifiable {
    let icon: String
    let title: String
    let detail: String?

    var id: String { title }
}

@safe
private struct TerminalTipRow: View {
    let tip: TerminalTip
    let tint: Color

    var body: some View {
        HStack(spacing: 14) {
            SheetIconTile(systemName: tip.icon, tint: tint)

            VStack(alignment: .leading, spacing: 3) {
                Text(tip.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)

                if let detail = tip.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(AppTheme.secondaryText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
