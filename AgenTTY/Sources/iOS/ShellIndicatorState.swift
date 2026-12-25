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

    private var confirmed = ShellSelection(windowIds: [], activePosition: 0)
    private var prediction: ShellSelection?
    private var displayed: ShellSelection { prediction ?? confirmed }
    var windowCount: Int { displayed.windowIds.count }
    var activePosition: Int { displayed.activePosition }
    var activeWindowId: Int? { displayed.activeWindowID }

    private(set) var unreadPositions: Set<Int> = []
    private(set) var activeShellTitle = ""
    private(set) var activeShellTitleSlideDirection: ShellTitleSlideDirection = .none
    private(set) var activeShellSwipePreviewProgress: CGFloat = 0
    private(set) var activeShellSwipeReleaseVelocityX: CGFloat = 0
    private(set) var activeWorkingDirectoryLabel = ""
    private(set) var activeGitBranchLabel = ""
    private(set) var spacebarShellCards: [SpacebarShellCard] = []

    @ObservationIgnored
    private var nextProvisionalWindowID = -1
    @ObservationIgnored
    private var unreadWindowIds: Set<Int> = []
    @ObservationIgnored
    private var shellTitlesByWindowID: [Int: String] = [:]
    @ObservationIgnored
    private var shellContextsByWindowID: [Int: ShellContext] = [:]
    @ObservationIgnored
    private var lastReportedSpacebarTitleCharacterLimit: Int?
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

    func update(_ selection: ShellSelection) {
        let previous = displayed
        confirmed = selection
        shellTitlesByWindowID = shellTitlesByWindowID.filter { selection.windowIds.contains($0.key) }
        shellContextsByWindowID = shellContextsByWindowID.filter { selection.windowIds.contains($0.key) }
        if prediction == nil {
            refreshSelection(from: previous)
        }
    }

    func canSwipe(_ direction: TerminalShellSwipeDirection) -> Bool {
        switch direction {
        case .backward: activePosition > 0
        case .forward: activePosition + 1 < windowCount || windowCount < TerminalBridge.maxTmuxShellCount
        }
    }

    func predictSwipe(_ direction: TerminalShellSwipeDirection) {
        guard canSwipe(direction) else { return }
        let previous = displayed
        var ids = previous.windowIds
        let position = previous.activePosition + (direction == .forward ? 1 : -1)
        if position >= ids.count {
            ids.append(nextProvisionalWindowID)
            nextProvisionalWindowID -= 1
        }
        prediction = ShellSelection(windowIds: ids, activePosition: position)
        refreshSelection(from: previous)
    }

    func finishSwipes() {
        cancelActiveShellSwipePreview()
        guard let prediction else { return }
        self.prediction = nil
        refreshSelection(from: prediction)
    }

    private func refreshSelection(from previous: ShellSelection) {
        if let activeWindowId {
            unreadWindowIds.remove(activeWindowId)
        }

        activeShellTitleSlideDirection = slideDirection(from: previous)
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

        guard confirmed.windowIds.contains(windowId) else { return }
        navigateToWindow?(windowId)
        if unreadWindowIds.remove(windowId) != nil {
            recomputeUnreadPositions()
        }
    }

    func updateWindowTitle(windowID: Int, title: String) {
        guard shellTitleAIEnabled else { return }
        guard confirmed.windowIds.contains(windowID) else { return }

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
        guard confirmed.windowIds.contains(windowID) else { return }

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

    private func recomputeUnreadPositions() {
        let ids = displayed.windowIds
        unreadPositions = Set(ids.indices.filter { unreadWindowIds.contains(ids[$0]) })
    }

    private func recomputeSpacebarShellCards() {
        let ids = displayed.windowIds
        guard !ids.isEmpty else {
            spacebarShellCards = []
            return
        }
        spacebarShellCards = ids.enumerated().map { position, windowID in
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
                position: ids.count,
                title: "",
                isActive: false,
                isCreatePlaceholder: true
            )
        ]
    }

    private var confirmedActiveWindowID: Int? {
        activeWindowId.flatMap { confirmed.windowIds.contains($0) ? $0 : nil }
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

    private func slideDirection(from previous: ShellSelection) -> ShellTitleSlideDirection {
        guard let activeWindowId, previous.activeWindowID != nil, previous.activeWindowID != activeWindowId else {
            return .none
        }

        if let indexInPrevious = previous.windowIds.firstIndex(of: activeWindowId) {
            switch indexInPrevious - previous.activePosition {
            case 1:
                return .forward
            case -1:
                return .backward
            default:
                return .none
            }
        }

        let appendedOneWindow = displayed.windowIds.count == previous.windowIds.count + 1
            && displayed.windowIds.starts(with: previous.windowIds)
        return appendedOneWindow
            && activePosition == previous.activePosition + 1
            && activePosition == displayed.windowIds.count - 1 ? .forward : .none
    }

    private func quickSwitcherCardTitle(windowID: Int, position: Int) -> String {
        if let title = shellTitlesByWindowID[windowID] {
            return title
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
