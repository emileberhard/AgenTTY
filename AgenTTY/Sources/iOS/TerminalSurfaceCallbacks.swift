import Foundation
import GhosttyKit
import UIKit

nonisolated func ghosttySurfacePtyInputCallback(
    _ userdata: UnsafeMutableRawPointer?,
    _ data: UnsafePointer<CChar>?,
    _ len: UInt
) {
        guard let userdata = unsafe userdata, let data = unsafe data, len > 0 else { return }

        // Retain before hopping actors so userdata stays alive until MainActor consumption.
        let retainedView = unsafe Unmanaged<TerminalSurfaceViewIOS>.fromOpaque(userdata).retain()
        let retainedViewAddress = unsafe UInt(bitPattern: retainedView.toOpaque())
        let bytes = unsafe Data(bytes: data, count: Int(len))

        Task { @MainActor in
            guard
                let resolvedUserdata = unsafe UnsafeMutableRawPointer(bitPattern: retainedViewAddress)
            else {
                return
            }
            let view = unsafe Unmanaged<TerminalSurfaceViewIOS>.fromOpaque(resolvedUserdata).takeRetainedValue()
            view.handlePtyInputFromGhosttyCallback(bytes)
        }
    }

struct QuantizationSignature: Equatable {
    let requestedWidthPx: Int
    let requestedHeightPx: Int
    let reportedWidthPx: Int
    let reportedHeightPx: Int
    let columns: Int
    let rows: Int
    let cellWidthPx: Int
    let cellHeightPx: Int
    let requestedRemainderWidthPx: Int
    let requestedRemainderHeightPx: Int
}

struct ShellSelection: Equatable {
    let windowIds: [Int]
    let activePosition: Int

    init(windowIds: [Int], activePosition: Int) {
        self.windowIds = windowIds
        self.activePosition = max(0, min(activePosition, windowIds.count - 1))
    }

    var activeWindowID: Int? {
        windowIds.isEmpty ? nil : windowIds[activePosition]
    }
}

struct SurfaceGeometry: Equatable {
    let widthPx: Int
    let heightPx: Int
    let scale: CGFloat
}

struct TerminalWindowSyncSignature: Equatable {
    let columns: Int
    let rows: Int
    let widthPx: Int
    let heightPx: Int
}
