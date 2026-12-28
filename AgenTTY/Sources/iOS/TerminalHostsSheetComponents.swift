import SwiftUI
import UIKit

@safe
struct HostSetupMethodPickerView: View {
    let onSelectRoute: (HostsRoute) -> Void

    var body: some View {
        List {
            ForEach(HostSetupMethod.allCases, id: \.self) { method in
                Button {
                    onSelectRoute(method.route)
                } label: {
                    HostSetupMethodRow(method: method)
                }
                .listRowBackground(AppTheme.sheetListRowBackground)
            }
        }
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 4, for: .scrollContent)
        .containerBackground(.clear, for: .navigation)
        .navigationTitle("New Host")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@safe
struct HostInfoRow: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(AppTheme.secondaryText)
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
}

@safe
struct HostCommandRow: View {
    let command: String

    @State private var copyCount = 0
    @State private var hasCopied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = command
            copyCount += 1
        } label: {
            HStack(spacing: 12) {
                Text(command)
                    .font(.footnote.monospaced())
                    .foregroundStyle(AppTheme.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: hasCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(hasCopied ? .green : AppTheme.secondaryText)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 20, height: 20)
            }
            .padding(.vertical, 6)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(hasCopied ? "Copied" : "Copy command")
        .accessibilityValue(command)
        .sensoryFeedback(.selection, trigger: copyCount)
        .listRowBackground(AppTheme.sheetListRowBackground)
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            hasCopied = true
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            hasCopied = false
        }
    }
}

@safe
struct HostCardRow: View {
    let host: AgenTTYHost
    let isActive: Bool
    let reachabilityState: HostReachabilityState

    private var endpointSummary: String {
        let endpoint = "\(host.username)@\(host.address)"
        return host.port == AgenTTYConnection.defaultPort ? endpoint : "\(endpoint):\(host.port)"
    }

    private var awaitsPasswordSignIn: Bool {
        if case .passwordBootstrap = host.authentication { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 14) {
            SheetIconTile(systemName: "server.rack", tint: isActive ? .green : .teal)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(host.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryText)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    HostReachabilityLabel(state: reachabilityState)
                        .font(.caption)
                        .fixedSize()
                }

                Text(endpointSummary)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if awaitsPasswordSignIn {
                    Text("First sign-in pending")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SheetDisclosureChevron()
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

@safe
struct NotificationIssueRow: View {
    let issue: AgenTTYNotificationIssue
    let retry: () -> Void

    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 14) {
            SheetIconTile(systemName: "bell.slash", tint: .orange)

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppTheme.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)

            switch issue {
            case .permissionDenied:
                Button("Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        openURL(url)
                    }
                }
                .buttonStyle(.bordered)
            case .hostSetupFailed:
                Button("Retry", action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }

    private var title: String {
        switch issue {
        case .permissionDenied:
            "Notifications are off for AgenTTY"
        case .hostSetupFailed:
            "Couldn’t set up notifications on this host"
        }
    }
}

@safe
struct HostReachabilityLabel: View {
    let state: HostReachabilityState

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(state.tint)
                .frame(width: 7, height: 7)

            Text(state.title)
                .foregroundStyle(AppTheme.secondaryText)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

@safe
private struct HostSetupMethodRow: View {
    let method: HostSetupMethod

    var body: some View {
        HStack(spacing: 14) {
            SheetIconTile(systemName: method.iconName, tint: .teal)

            VStack(alignment: .leading, spacing: 3) {
                Text(method.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryText)

                Text(method.subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            SheetDisclosureChevron()
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }
}
