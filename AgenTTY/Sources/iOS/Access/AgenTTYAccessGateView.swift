import SwiftUI

@safe
struct AgenTTYAccessGateView: View {
    @Environment(AgenTTYLifetimeAccessController.self) private var accessController
    let analyticsClient: AgenTTYAnalyticsClient

    private static let usageFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        return formatter
    }()

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    Image(systemName: "terminal")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(AppTheme.darkModePrimaryText)
                        .frame(width: 58, height: 58)
                        .background(AppTheme.accent.gradient, in: .rect(cornerRadius: 18, style: .continuous))
                        .accessibilityHidden(true)

                    Text("Your free \(formattedUsage(AgenTTYTrialPolicy.usageLimit)) are used up")
                        .font(.title2.bold())
                        .foregroundStyle(AppTheme.primaryText)

                    Text("Buy AgenTTY once and keep it. No subscription.")
                        .foregroundStyle(AppTheme.secondaryText)
                }
                .multilineTextAlignment(.center)

                actions
            }
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity)
            .padding(24)
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.basedOnSize)
        .background(AppTheme.terminalBackground, ignoresSafeAreaEdges: .all)
        .task {
            await analyticsClient.recordPaywall(
                AgenTTYAnalyticsPaywallEvent(
                    stage: .shown,
                    accessState: accessController.analyticsAccessState
                )
            )
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                Task {
                    recordPaywallEvent(.purchaseTapped)
                    await accessController.purchaseLifetimeAccess()
                }
            } label: {
                actionLabel(
                    accessController.purchaseButtonLabel,
                    isRunning: accessController.flowState == .purchasing
                )
            }
            .buttonStyle(.glassProminent)
            .tint(AppTheme.accent)
            .disabled(accessController.isWorking)

            Button {
                Task {
                    recordPaywallEvent(.restoreTapped)
                    await accessController.restorePurchases()
                }
            } label: {
                actionLabel(
                    "Restore Purchase",
                    isRunning: accessController.flowState == .restoring
                )
            }
            .buttonStyle(.glass)
            .disabled(accessController.isWorking)

            Button("Check the App Store Again") {
                Task {
                    recordPaywallEvent(.retryLookupTapped)
                    await accessController.retryFromPaywall()
                }
            }
            .font(.subheadline)
            .foregroundStyle(AppTheme.secondaryText)
            .frame(minHeight: 44)
            .disabled(accessController.isWorking)

            if let statusMessage = accessController.statusMessage {
                Text(statusMessage)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func actionLabel(_ title: String, isRunning: Bool) -> some View {
        HStack(spacing: 10) {
            if isRunning {
                ProgressView()
                    .controlSize(.small)
            }
            Text(title)
                .font(.headline)
        }
        .frame(maxWidth: .infinity, minHeight: 48)
    }

    private func recordPaywallEvent(_ stage: AgenTTYAnalyticsPaywallStage) {
        let accessState = accessController.analyticsAccessState
        Task {
            await analyticsClient.recordPaywall(
                AgenTTYAnalyticsPaywallEvent(stage: stage, accessState: accessState)
            )
        }
    }

    private func formattedUsage(_ interval: TimeInterval) -> String {
        let sanitizedInterval = max(0, interval.rounded(.down))
        return Self.usageFormatter.string(from: sanitizedInterval) ?? "0 minutes"
    }
}

#if DEBUG
#Preview("Expired Trial Paywall") {
    AgenTTYAccessGateView(analyticsClient: AgenTTYAnalyticsClient(flavor: .main))
        .environment(AgenTTYLifetimeAccessController.previewExpiredTrial())
        .preferredColorScheme(.dark)
}
#endif
