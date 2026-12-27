import SwiftUI

@safe
struct GhosttyTerminalViewIOS: View {
    let ghostty: GhosttyRuntime
    let inputRouter: TerminalInputRouter
    let shellState: ShellIndicatorState
    let keyStore: AgenTTYSSHKeyStore
    let passwordStore: AgenTTYSSHPasswordStore
    let hostStore: AgenTTYHostStore
    let trustedHostKeyStore: AgenTTYTrustedHostKeyStore
    let analyticsClient: AgenTTYAnalyticsClient
    let activeHost: AgenTTYHost?
    let hasNoHosts: Bool
    let terminalFontSize: Double
    let themeNonce: Int
    let systemKeyboardIsActive: Bool
    let shortcutExecutionContext: AgenTTYShortcutExecutionContext

    var body: some View {
        GeometryReader { geo in
            GhosttySurfaceRepresentableIOS(terminal: self, size: geo.size)
        }
    }
}

@safe
private struct GhosttySurfaceRepresentableIOS: UIViewRepresentable {
    final class Coordinator {
        var lastThemeNonce: Int?
    }

    let terminal: GhosttyTerminalViewIOS
    let size: CGSize

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> TerminalSurfaceViewIOS {
        let view = TerminalSurfaceViewIOS(
            ghostty: terminal.ghostty,
            keyStore: terminal.keyStore,
            passwordStore: terminal.passwordStore,
            hostStore: terminal.hostStore,
            trustedHostKeyStore: terminal.trustedHostKeyStore,
            analyticsClient: terminal.analyticsClient
        )
        view.attachInputRouter(terminal.inputRouter)
        view.attachShellState(terminal.shellState)
        view.updateHostAvailability(terminal.hasNoHosts)
        view.updateActiveHost(terminal.activeHost)
        view.updateSystemKeyboardActive(terminal.systemKeyboardIsActive)
        return view
    }

    func updateUIView(_ uiView: TerminalSurfaceViewIOS, context: Context) {
        let themeDidChange = if let previousThemeNonce = context.coordinator.lastThemeNonce {
            previousThemeNonce != terminal.themeNonce
        } else {
            false
        }
        context.coordinator.lastThemeNonce = terminal.themeNonce
        let targetBackgroundColor = terminal.ghostty.terminalBackgroundUIColor
        let boundsSize = uiView.bounds.size
        let hasUsableBounds = boundsSize.width > 0 && boundsSize.height > 0
        let effectiveSize = hasUsableBounds ? boundsSize : size

        if themeDidChange || EsmaDiagnostics.verboseLoggingEnabled {
            let sizeSource = hasUsableBounds ? "bounds" : "geometry"
            EsmaLog.ghostty.info(
                "updateUIView themeDidChange=\(themeDidChange) size_source=\(sizeSource, privacy: .public) geometry_pt=\(size.width, privacy: .public)x\(size.height, privacy: .public) bounds_pt=\(boundsSize.width, privacy: .public)x\(boundsSize.height, privacy: .public)"
            )
        }

        uiView.attachInputRouter(terminal.inputRouter)
        uiView.attachShellState(terminal.shellState)
        uiView.updateHostAvailability(terminal.hasNoHosts)
        uiView.updateActiveHost(terminal.activeHost)
        uiView.updateSystemKeyboardActive(terminal.systemKeyboardIsActive)
        if let request = terminal.shortcutExecutionContext.pendingForegroundCommand {
            uiView.handleShortcutShellCommand(request) { succeeded in
                terminal.shortcutExecutionContext.completeForegroundCommand(
                    id: request.id,
                    succeeded: succeeded
                )
            }
        }
        uiView.applyTerminalFontSize(terminal.terminalFontSize)
        if themeDidChange || uiView.backgroundColor?.isEqual(targetBackgroundColor) != true {
            uiView.backgroundColor = targetBackgroundColor
        }
        uiView.sizeDidChange(effectiveSize, reason: "swiftui-update")
        if themeDidChange {
            uiView.scheduleThemeResyncPasses(reason: "theme-deferred-resync")
            uiView.sendSyntheticTerminalFocusRefresh(reason: "theme-change")
        }
    }
}
