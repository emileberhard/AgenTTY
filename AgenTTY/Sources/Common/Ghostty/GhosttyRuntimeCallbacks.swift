import Foundation
import GhosttyKit
import UIKit

nonisolated func ghosttyRuntimeWakeupCallback(_ userdata: UnsafeMutableRawPointer?) {
    guard let userdata = unsafe userdata else { return }
    let retainedRuntime = unsafe Unmanaged<GhosttyRuntime>.fromOpaque(userdata).retain()
    let retainedRuntimeAddress = unsafe UInt(bitPattern: retainedRuntime.toOpaque())
    Task { @MainActor in
        guard
            let resolvedUserdata = unsafe UnsafeMutableRawPointer(bitPattern: retainedRuntimeAddress)
        else {
            return
        }
        let runtime = unsafe Unmanaged<GhosttyRuntime>.fromOpaque(resolvedUserdata).takeRetainedValue()
        runtime.tick()
    }
}

nonisolated func ghosttyRuntimeActionCallback(
    _ app: ghostty_app_t?,
    _ target: ghostty_target_s,
    _ action: ghostty_action_s
) -> Bool {
    switch unsafe action.tag {
    case GHOSTTY_ACTION_RENDERER_HEALTH:
        let status = unsafe action.action.renderer_health != GHOSTTY_RENDERER_HEALTH_UNHEALTHY
            ? "healthy"
            : "unhealthy"
        EsmaLog.ghostty.info("ghostty action renderer_health=\(status, privacy: .public)")
        return false
    case GHOSTTY_ACTION_OPEN_URL:
        return unsafe handleOpenURLAction(action.action.open_url)
    default:
        return false
    }
}

nonisolated private func handleOpenURLAction(_ action: ghostty_action_open_url_s) -> Bool {
    guard let pointer = unsafe action.url else { return false }
    let bytes = unsafe UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: Int(action.len))
    let text = unsafe String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: text), let scheme = url.scheme, !scheme.isEmpty else {
        EsmaLog.ghostty.error("ghostty action open_url rejected invalid URL")
        return true
    }

    Task { @MainActor in
        let didOpen = await UIApplication.shared.open(url)
        EsmaLog.ghostty.info("ghostty action open_url scheme=\(scheme, privacy: .public) opened=\(didOpen)")
    }
    return true
}
