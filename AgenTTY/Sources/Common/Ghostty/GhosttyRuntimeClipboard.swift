import Foundation
import GhosttyKit
import UIKit

nonisolated func ghosttyRuntimeClipboardReadCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ state: UnsafeMutableRawPointer?
) {
    guard let userdata = unsafe userdata else { return }
    unsafe complete(userdata: userdata, state: state, confirmed: false) { UIPasteboard.general.string ?? "" }
}

nonisolated func ghosttyRuntimeClipboardConfirmReadCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ string: UnsafePointer<CChar>?,
    _ state: UnsafeMutableRawPointer?,
    _ request: ghostty_clipboard_request_e
) {
    _ = request
    guard let userdata = unsafe userdata, let string = unsafe string else { return }

    let copiedText = unsafe String(cString: string)
    unsafe complete(userdata: userdata, state: state, confirmed: true) { copiedText }
}

nonisolated private func complete(
    userdata: UnsafeMutableRawPointer,
    state: UnsafeMutableRawPointer?,
    confirmed: Bool,
    text: @escaping @MainActor @Sendable () -> String
) {
    let retainedView = unsafe Unmanaged<AnyObject>.fromOpaque(userdata).retain()
    let retainedUserdataAddress = unsafe UInt(bitPattern: retainedView.toOpaque())
    let stateAddress = unsafe state.map { UInt(bitPattern: $0) }

    Task { @MainActor in
        guard
            let resolvedUserdata = unsafe UnsafeMutableRawPointer(bitPattern: retainedUserdataAddress)
        else {
            return
        }
        let view = unsafe Unmanaged<AnyObject>.fromOpaque(resolvedUserdata).takeRetainedValue()
        let resolvedState = unsafe stateAddress.flatMap(UnsafeMutableRawPointer.init(bitPattern:))
        guard let surface = unsafe resolveSurface(from: view) else { return }

        text().withCString { copiedCString in
            unsafe ghostty_surface_complete_clipboard_request(surface, copiedCString, resolvedState, confirmed)
        }
    }
}

nonisolated func ghosttyRuntimeClipboardWriteCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ location: ghostty_clipboard_e,
    _ content: UnsafePointer<ghostty_clipboard_content_s>?,
    _ len: Int,
    _ confirm: Bool
) {
    _ = unsafe userdata
    _ = location
    guard !confirm else { return }
    guard let content = unsafe content, len > 0 else { return }

    guard let text = unsafe extractPlainText(from: content, count: len) else { return }
    Task { @MainActor in
        UIPasteboard.general.string = text
    }
}

nonisolated private func extractPlainText(
    from content: UnsafePointer<ghostty_clipboard_content_s>,
    count: Int
) -> String? {
    let items = unsafe UnsafeBufferPointer(start: content, count: count)
    for index in 0..<items.count {
        let item = unsafe items[index]
        guard let mime = unsafe item.mime else { continue }
        if unsafe String(cString: mime) == "text/plain" {
            guard let itemData = unsafe item.data else { continue }
            return unsafe String(cString: itemData)
        }
    }
    return nil
}

@MainActor
private func resolveSurface(from view: AnyObject) -> ghostty_surface_t? {
    guard let provider = view as? GhosttySurfaceProvider else { return nil }
    return unsafe provider.ghosttySurface
}
