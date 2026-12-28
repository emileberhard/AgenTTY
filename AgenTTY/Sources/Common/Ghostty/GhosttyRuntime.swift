import Foundation
import GhosttyKit
import UIKit

@safe
@MainActor
protocol GhosttySurfaceProvider: AnyObject {
    var ghosttySurface: ghostty_surface_t? { get }
}

@safe
@MainActor
final class GhosttyRuntime {
    private var app: ghostty_app_t!
    private var appIsActive = true

    var terminalBackgroundUIColor: UIColor {
        AppTheme.ghosttyResolvedTheme.background
    }

    init() {
        Self.configureIOSEmbeddedEnvironment()
        let settings = AgenTTYGhosttyConfig.settings(theme: AgenTTYThemeSelection.persistedThemeName())
        let arguments = ["agentty"] + settings.map { "--\($0)" }
        let argv = unsafe UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: arguments.count)
        for (index, argument) in arguments.enumerated() {
            unsafe (argv + index).initialize(to: strdup(argument))
        }
        guard unsafe ghostty_init(UInt(arguments.count), argv) == GHOSTTY_SUCCESS else {
            fatalError("ghostty_init failed")
        }

        guard let config = unsafe ghostty_config_new() else {
            fatalError("ghostty_config_new failed")
        }

        unsafe ghostty_config_load_cli_args(config)
        unsafe ghostty_config_finalize(config)
        _ = unsafe logConfigDiagnostics(config: config, context: "config")
        AppTheme.applyGhosttyResolvedTheme(unsafe resolvedTheme(from: config))

        var runtimeCfg = unsafe ghostty_runtime_config_s(
            userdata: unsafe Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: true,
            wakeup_cb: ghosttyRuntimeWakeupCallback,
            action_cb: ghosttyRuntimeActionCallback,
            read_clipboard_cb: ghosttyRuntimeClipboardReadCallback,
            confirm_read_clipboard_cb: ghosttyRuntimeClipboardConfirmReadCallback,
            write_clipboard_cb: ghosttyRuntimeClipboardWriteCallback,
            close_surface_cb: nil
        )

        guard let app = unsafe ghostty_app_new(&runtimeCfg, config) else {
            fatalError("ghostty_app_new failed")
        }
        unsafe self.app = app
        EsmaLog.ghostty.info("app created")

        unsafe ghostty_app_set_focus(app, true)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
    }

    func makeSurface(for view: GhosttySurfaceProvider) -> ghostty_surface_t? {
        var cfg = unsafe ghostty_surface_config_new()
        let viewObject = view as AnyObject
        unsafe cfg.userdata = Unmanaged.passUnretained(viewObject).toOpaque()

        unsafe cfg.platform_tag = GHOSTTY_PLATFORM_IOS
        unsafe cfg.platform = ghostty_platform_u(ios: ghostty_platform_ios_s(
            uiview: Unmanaged.passUnretained(viewObject).toOpaque()
        ))
        let viewScale = (view as? UIView)?.window?.windowScene?.screen.scale
            ?? (view as? UIView)?.traitCollection.displayScale
            ?? 2.0
        unsafe cfg.scale_factor = Double(viewScale)

        unsafe cfg.font_size = Float(TerminalFontSizeSetting.persistedValue())

        let surface = unsafe ghostty_surface_new(app, &cfg)
        if unsafe surface == nil {
            EsmaLog.ghostty.error("surface create failed")
        } else {
            EsmaLog.ghostty.info("surface created")
        }
        return unsafe surface
    }

    func tick() {
        guard appIsActive else { return }
        unsafe ghostty_app_tick(app)
    }

    func render(surface: ghostty_surface_t) {
        guard appIsActive else { return }
        unsafe ghostty_surface_refresh(surface)
        unsafe ghostty_surface_draw(surface)
        unsafe ghostty_app_tick(app)
    }

    @objc private func appDidBecomeActive() {
        appIsActive = true
        unsafe ghostty_app_set_focus(app, true)
        EsmaLog.ghostty.info("app active: resumed ghostty rendering")
    }

    @objc private func appDidResignActive() {
        appIsActive = false
        unsafe ghostty_app_set_focus(app, false)
        EsmaLog.ghostty.info("app inactive: paused ghostty rendering")
    }

    func applyTheme(named themeName: String) -> Bool {
        guard let config = unsafe ghostty_config_new() else {
            EsmaLog.ghostty.error("theme switch: ghostty_config_new failed")
            return false
        }
        defer { unsafe ghostty_config_free(config) }

        let settings = AgenTTYGhosttyConfig.settings(theme: themeName).joined(separator: "\n")
        settings.withCString { ptr in
            unsafe ghostty_config_load_string(config, ptr, UInt(settings.utf8.count))
        }
        unsafe ghostty_config_finalize(config)

        guard unsafe logConfigDiagnostics(config: config, context: "theme switch") else {
            return false
        }

        unsafe ghostty_app_update_config(app, config)
        AppTheme.applyGhosttyResolvedTheme(unsafe resolvedTheme(from: config))
        EsmaLog.ghostty.info("applied runtime theme: \(themeName, privacy: .public)")
        return true
    }

    private static func configureIOSEmbeddedEnvironment() {
        let xdgConfigRoot = URL.applicationSupportDirectory.appending(path: "ghostty-xdg", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: xdgConfigRoot, withIntermediateDirectories: true)
            unsafe setenv("XDG_CONFIG_HOME", xdgConfigRoot.path, 1)
        } catch {
            EsmaLog.ghostty.error(
                "failed to create iOS ghostty XDG config dir: \(error.localizedDescription, privacy: .public)"
            )
        }

        let resources = Bundle.main.bundleURL.appending(path: "ghostty", directoryHint: .isDirectory)
        unsafe setenv("GHOSTTY_RESOURCES_DIR", resources.path, 1)
    }
}
