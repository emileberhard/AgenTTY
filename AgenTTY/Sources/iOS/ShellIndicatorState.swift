import Foundation
import Observation
import CoreGraphics

@MainActor
@Observable
final class ShellIndicatorState {
    static let createShellPlaceholderWindowID = Int.min

    enum ShellTitleSlideDirection: Equatable {
        case none
        case forward
        case backward
    }

    struct SpacebarShellCard: Identifiable, Equatable {
        let windowID: Int
        let position: Int
        let title: String
        let isActive: Bool
        let isCreatePlaceholder: Bool

        var id: Int { windowID }
    }

    private struct ShellContext: Equatable {
        let workingDirectoryPath: String
        let branchName: String?
    }

    private(set) var windowCount = 0
    private(set) var activePosition = 0
    private(set) var activeWindowId: Int?
    private(set) var unreadPositions: Set<Int> = []
    private(set) var isSwipeEmphasized = false
    private(set) var activeShellTitle = ""
    private(set) var activeShellTitleSlideDirection: ShellTitleSlideDirection = .none
    private(set) var activeShellSwipePreviewProgress: CGFloat = 0
    private(set) var activeShellSwipeReleaseVelocityX: CGFloat = 0
    private(set) var activeWorkingDirectoryLabel = ""
    private(set) var activeGitBranchLabel = ""
    private(set) var spacebarShellCards: [SpacebarShellCard] = []

    @ObservationIgnored
    private var canonicalWindowIds: [Int] = []
    @ObservationIgnored
    private(set) var displayedWindowIDs: [Int] = []
    @ObservationIgnored
    private var unreadWindowIds: Set<Int> = []
    @ObservationIgnored
    private var shellTitlesByWindowID: [Int: String] = [:]
    @ObservationIgnored
    private var shellContextsByWindowID: [Int: ShellContext] = [:]
    @ObservationIgnored
    private var lastReportedSpacebarTitleCharacterLimit: Int?
    @ObservationIgnored
    private var swipeEmphasisResetWorkItem: DispatchWorkItem?
    @ObservationIgnored
    private let swipeEmphasisHoldDuration: TimeInterval = 0.75
    @ObservationIgnored
    private let shellTitleAIEnabled: Bool
    @ObservationIgnored
    private static let swipePreviewProgressTolerance: CGFloat = 0.001
    @ObservationIgnored
    private static let swipeReleaseVelocityTolerance: CGFloat = 0.25
    @ObservationIgnored
    private static let abbreviatedHomeDirectoryRoots: Set<String> = ["Users", "home"]

    init(shellTitleAIEnabled: Bool = AgenTTYFeatureFlags.shellTitleAIEnabled) {
        self.shellTitleAIEnabled = shellTitleAIEnabled
    }

    var navigateToWindow: ((Int) -> Void)?
    var createAndNavigateToNewWindow: (() -> Void)?
    var spacebarTitleCharacterLimitDidChange: ((Int) -> Void)?

    func update(windowCount _: Int, activePosition: Int, windowIds: [Int]) {
        canonicalWindowIds = windowIds
        shellTitlesByWindowID = shellTitlesByWindowID.filter { windowIds.contains($0.key) }
        shellContextsByWindowID = shellContextsByWindowID.filter { windowIds.contains($0.key) }
        applyOptimistic(windowIds: windowIds, activePosition: activePosition)
    }

    func applyOptimistic(windowIds: [Int], activePosition: Int) {
        let previousWindowIDs = displayedWindowIDs
        let previousActivePosition = self.activePosition
        displayedWindowIDs = windowIds
        windowCount = windowIds.count
        self.activePosition = windowIds.isEmpty ? 0 : min(max(activePosition, 0), windowIds.count - 1)
        activeWindowId = windowIds.isEmpty ? nil : windowIds[self.activePosition]
        if let activeWindowId {
            unreadWindowIds.remove(activeWindowId)
        }

        activeShellTitleSlideDirection = slideDirection(
            previousWindowIDs: previousWindowIDs,
            previousActivePosition: previousActivePosition
        )
        recomputeUnreadPositions()
        recomputeSpacebarShellCards()
        recomputeActiveShellTitle()
        recomputeActiveShellContextLabels()
    }

    func markUnread(_ windowId: Int) {
        if unreadWindowIds.insert(windowId).inserted {
            recomputeUnreadPositions()
        }
    }

    func navigateAndClearUnread(_ windowId: Int) {
        if windowId == Self.createShellPlaceholderWindowID {
            createAndNavigateToNewWindow?()
            return
        }

        guard canonicalWindowIds.contains(windowId) else { return }
        navigateToWindow?(windowId)
        if unreadWindowIds.remove(windowId) != nil {
            recomputeUnreadPositions()
        }
    }

    func windowId(at position: Int) -> Int? {
        guard position >= 0, position < displayedWindowIDs.count else { return nil }
        return displayedWindowIDs[position]
    }

    func updateWindowTitle(windowID: Int, title: String) {
        guard shellTitleAIEnabled else { return }
        guard canonicalWindowIds.contains(windowID) else { return }

        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextTitle = normalizedTitle.isEmpty ? nil : normalizedTitle
        guard shellTitlesByWindowID[windowID] != nextTitle else { return }
        shellTitlesByWindowID[windowID] = nextTitle
        if windowID == activeWindowId {
            activeShellTitleSlideDirection = .none
        }
        recomputeSpacebarShellCards()
        recomputeActiveShellTitle()
    }

    func updateWindowWorkingDirectory(windowID: Int, workingDirectoryPath: String) {
        let normalizedPath = Self.normalizeWorkingDirectoryPath(workingDirectoryPath)
        let context = shellContextsByWindowID[windowID]
        updateWindowContext(
            windowID: windowID,
            workingDirectoryPath: normalizedPath,
            branchName: context?.workingDirectoryPath == normalizedPath ? context?.branchName : nil
        )
    }

    func updateWindowContext(windowID: Int, workingDirectoryPath: String, branchName: String?) {
        guard canonicalWindowIds.contains(windowID) else { return }

        shellContextsByWindowID[windowID] = ShellContext(
            workingDirectoryPath: Self.normalizeWorkingDirectoryPath(workingDirectoryPath),
            branchName: Self.normalizeBranchName(branchName)
        )
        recomputeSpacebarShellCards()
        recomputeActiveShellContextLabels()
    }

    func reportSpacebarTitleCharacterLimit(_ maxCharacters: Int) {
        let normalizedLimit = max(maxCharacters, 1)
        guard lastReportedSpacebarTitleCharacterLimit != normalizedLimit else { return }
        lastReportedSpacebarTitleCharacterLimit = normalizedLimit
        spacebarTitleCharacterLimitDidChange?(normalizedLimit)
    }

    func beginSwipeIndicatorEmphasis() {
        swipeEmphasisResetWorkItem?.cancel()
        swipeEmphasisResetWorkItem = nil
        isSwipeEmphasized = true
    }

    func updateActiveShellSwipePreview(translationX: CGFloat, viewWidth: CGFloat) {
        guard viewWidth > 0 else {
            if abs(activeShellSwipePreviewProgress) > Self.swipePreviewProgressTolerance {
                activeShellSwipePreviewProgress = 0
            }
            return
        }
        let normalizedProgress = max(min(translationX / viewWidth, 1), -1)
        if abs(activeShellSwipePreviewProgress - normalizedProgress) > Self.swipePreviewProgressTolerance {
            activeShellSwipePreviewProgress = normalizedProgress
        }
    }

    func updateActiveShellSwipeReleaseVelocity(velocityX: CGFloat) {
        guard velocityX.isFinite else {
            if abs(activeShellSwipeReleaseVelocityX) > Self.swipeReleaseVelocityTolerance {
                activeShellSwipeReleaseVelocityX = 0
            }
            return
        }
        if abs(activeShellSwipeReleaseVelocityX - velocityX) > Self.swipeReleaseVelocityTolerance {
            activeShellSwipeReleaseVelocityX = velocityX
        }
    }

    func cancelActiveShellSwipePreview() {
        if abs(activeShellSwipePreviewProgress) > Self.swipePreviewProgressTolerance {
            activeShellSwipePreviewProgress = 0
        }
        if abs(activeShellSwipeReleaseVelocityX) > Self.swipeReleaseVelocityTolerance {
            activeShellSwipeReleaseVelocityX = 0
        }
    }

    func endSwipeIndicatorEmphasis() {
        swipeEmphasisResetWorkItem?.cancel()

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.swipeEmphasisResetWorkItem = nil
            self.isSwipeEmphasized = false
        }
        swipeEmphasisResetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + swipeEmphasisHoldDuration, execute: work)
    }

    private func recomputeUnreadPositions() {
        unreadPositions = Set(displayedWindowIDs.indices.filter { unreadWindowIds.contains(displayedWindowIDs[$0]) })
    }

    private func recomputeSpacebarShellCards() {
        guard !displayedWindowIDs.isEmpty else {
            spacebarShellCards = []
            return
        }
        spacebarShellCards = displayedWindowIDs.enumerated().map { position, windowID in
            SpacebarShellCard(
                windowID: windowID,
                position: position,
                title: quickSwitcherCardTitle(windowID: windowID, position: position),
                isActive: position == activePosition,
                isCreatePlaceholder: false
            )
        } + [
            SpacebarShellCard(
                windowID: Self.createShellPlaceholderWindowID,
                position: displayedWindowIDs.count,
                title: "",
                isActive: false,
                isCreatePlaceholder: true
            )
        ]
    }

    private var confirmedActiveWindowID: Int? {
        activeWindowId.flatMap { canonicalWindowIds.contains($0) ? $0 : nil }
    }

    private func recomputeActiveShellTitle() {
        guard shellTitleAIEnabled, let confirmedActiveWindowID else {
            activeShellTitle = ""
            activeShellTitleSlideDirection = .none
            return
        }
        activeShellTitle = shellTitlesByWindowID[confirmedActiveWindowID] ?? ""
    }

    private func recomputeActiveShellContextLabels() {
        let context = confirmedActiveWindowID.flatMap { shellContextsByWindowID[$0] }
        activeWorkingDirectoryLabel = context.map { Self.workingDirectoryLabel(from: $0.workingDirectoryPath) } ?? ""
        activeGitBranchLabel = context?.branchName ?? ""
    }

    private func slideDirection(
        previousWindowIDs: [Int],
        previousActivePosition: Int
    ) -> ShellTitleSlideDirection {
        guard previousWindowIDs.indices.contains(previousActivePosition),
              let activeWindowId,
              previousWindowIDs[previousActivePosition] != activeWindowId else {
            return .none
        }

        if let indexInPrevious = previousWindowIDs.firstIndex(of: activeWindowId) {
            switch indexInPrevious - previousActivePosition {
            case 1:
                return .forward
            case -1:
                return .backward
            default:
                return .none
            }
        }

        let appendedOneWindow = displayedWindowIDs.count == previousWindowIDs.count + 1
            && displayedWindowIDs.starts(with: previousWindowIDs)
        return appendedOneWindow
            && activePosition == previousActivePosition + 1
            && activePosition == displayedWindowIDs.count - 1 ? .forward : .none
    }

    private func quickSwitcherCardTitle(windowID: Int, position: Int) -> String {
        let rawTitle = shellTitlesByWindowID[windowID] ?? ""
        let normalizedTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedTitle.isEmpty {
            return normalizedTitle
        }

        if let context = shellContextsByWindowID[windowID] {
            let workingDirectoryTitle = Self.quickSwitcherWorkingDirectoryLabel(
                from: context.workingDirectoryPath
            )
            if !workingDirectoryTitle.isEmpty {
                return workingDirectoryTitle
            }
        }

        return "shell \(position + 1)"
    }

    private static func normalizeWorkingDirectoryPath(_ path: String) -> String {
        path.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeBranchName(_ branchName: String?) -> String? {
        guard let branchName else { return nil }
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func quickSwitcherWorkingDirectoryLabel(from path: String) -> String {
        let normalizedPath = normalizeWorkingDirectoryPath(path)
        guard !normalizedPath.isEmpty else { return "" }
        guard normalizedPath != "/" else { return "/" }

        if normalizedPath == "~" || normalizedPath.hasPrefix("~/") {
            return normalizedPath
        }

        let pathComponents = normalizedPath.split(separator: "/", omittingEmptySubsequences: true)
        guard let firstComponent = pathComponents.first else {
            return normalizedPath
        }

        if pathComponents.count >= 2,
           abbreviatedHomeDirectoryRoots.contains(String(firstComponent))
        {
            let remainder = pathComponents.dropFirst(2).joined(separator: "/")
            return remainder.isEmpty ? "~" : "~/" + remainder
        }

        return normalizedPath
    }

    private static func workingDirectoryLabel(from path: String) -> String {
        let normalizedPath = normalizeWorkingDirectoryPath(path)
        guard !normalizedPath.isEmpty else { return "" }
        guard normalizedPath != "/" else { return "/" }

        if let leafComponent = normalizedPath.split(separator: "/", omittingEmptySubsequences: true).last {
            return String(leafComponent)
        }

        return normalizedPath
    }
}
