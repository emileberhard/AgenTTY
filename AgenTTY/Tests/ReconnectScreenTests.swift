import Foundation
import Testing
@testable import AgenTTY_iOS

private typealias Renderer = AgenTTYReconnectScreenRenderer

struct ReconnectScreenTests {
    private let notice = AgenTTYSSHRetryNotice(
        headline: "Can’t reach mini.local",
        hint: "Make sure this device is on the host’s network."
    )

    @Test
    func onlyConnectedPhaseAllowsHostInteraction() {
        #expect(AgenTTYHostConnectionPhase.connected.allowsHostInteraction)
        #expect(!AgenTTYHostConnectionPhase.connecting.allowsHostInteraction)
        #expect(!AgenTTYHostConnectionPhase.disconnected.allowsHostInteraction)
    }

    @Test
    func spinnerWrapsAcrossFramesInBothDirections() {
        let frameCount = Renderer.spinnerFrames.count
        #expect(Renderer.spinnerFrame(at: 0) == Renderer.spinnerFrames[0])
        #expect(Renderer.spinnerFrame(at: frameCount + 3) == Renderer.spinnerFrames[3])
        #expect(Renderer.spinnerFrame(at: -1) == Renderer.spinnerFrames[frameCount - 1])
        #expect(Renderer.spinnerFrames.allSatisfy { $0.count == 1 })
    }

    @Test
    func reduceMotionSlowsTheTickCadence() {
        #expect(Renderer.tickInterval(reduceMotion: true) > Renderer.tickInterval(reduceMotion: false))
    }

    @Test
    func firstAttemptSaysConnectingAndRetriesSayReconnecting() {
        let first = Renderer.headline(phase: .connecting(attempt: 0), hostLabel: "mac-mini")
        let retry = Renderer.headline(phase: .connecting(attempt: 2), hostLabel: "mac-mini")
        let waiting = Renderer.headline(phase: .waitingToRetry(attempt: 2, retryAt: Date()), hostLabel: "mac-mini")
        #expect(first.contains("mac-mini"))
        #expect(first != retry)
        #expect(retry == waiting)
        #expect(Renderer.headline(phase: .connecting(attempt: 0), hostLabel: "   ").contains("host"))
    }

    @Test
    func detailCombinesTheAttemptWithTheConnectionStage() {
        let now = Date()
        #expect(Renderer.detail(phase: .connecting(attempt: 0), now: now, progress: nil).isEmpty)
        #expect(Renderer.detail(phase: .connecting(attempt: 3), now: now, progress: nil).contains("3"))
        let stages: [SSHClientSession.Progress] = [.signingIn, .preparingHost, .startingTerminal]
        let details = stages.map { Renderer.detail(phase: .connecting(attempt: 2), now: now, progress: $0) }
        #expect(Set(details).count == 3)
        #expect(details.allSatisfy { $0.contains("2") })
    }

    @Test
    func retryCountdownRoundsUpAndNeverDropsBelowOneSecond() {
        let now = Date()
        let soon = AgenTTYReconnectScreenPhase.waitingToRetry(attempt: 7, retryAt: now.addingTimeInterval(3.2))
        let overdue = AgenTTYReconnectScreenPhase.waitingToRetry(attempt: 1, retryAt: now.addingTimeInterval(-5))

        #expect(Renderer.detail(phase: soon, now: now, progress: nil).contains("4s"))
        #expect(Renderer.detail(phase: overdue, now: now, progress: nil).contains("1s"))
    }

    @Test
    func narrowTerminalWrapsTheNoticeAtWordBoundaries() {
        let screen = draw(rows: 40, columns: 26)
        #expect(screen.contains(notice.headline))
        #expect(screen.contains("Make sure this device is\u{1B}[22m\r\n"))
        #expect(screen.contains("on the host’s network."))
    }

    @Test
    func wordsLongerThanTheLineAreSplit() {
        #expect(Renderer.wrapped("unreachable-host.example.com", columns: 12) == ["unreachabl", "e-host.exa", "mple.com"])
        #expect(
            Renderer.wrapped("Can’t reach averyveryverylonghostname", columns: 12)
                == ["Can’t", "reach", "averyveryv", "erylonghos", "tname"]
        )
    }

    @Test
    func shortTerminalsKeepTheNoticeHeadlineBeforeDroppingIt() {
        for rows in [6, 8] {
            let text = draw(rows: rows, columns: 80)
            #expect(text.contains(notice.headline))
            #expect(!text.contains(notice.hint))
        }
        let smallest = draw(rows: 4, columns: 80)
        #expect(!smallest.contains(notice.headline))
        #expect(smallest.contains("mac-mini"))
        #expect(smallest.contains("signing in"))
    }

    @Test
    func everyLayoutFitsInsideTheTerminal() {
        for rows in 3...60 {
            for columns in [12, 40, 120] {
                let layout = Renderer.layout(rows: rows, columns: columns, notice: notice)
                #expect(layout.topPadding + layout.slots.count <= rows, "rows=\(rows) columns=\(columns)")
            }
        }
    }

    @Test
    func centeringPadsAndTruncates() {
        #expect(Renderer.centered("abc", columns: 9) == "   abc")
        #expect(Renderer.centered("abcdef", columns: 4) == "abcd")
        #expect(Renderer.centered("", columns: 10) == "")
    }

    private func draw(rows: Int, columns: Int) -> String {
        renderedText(Renderer.fullScreenData(
            phase: .connecting(attempt: 2), hostLabel: "mac-mini", columns: columns, rows: rows,
            tick: 0, now: Date(), notice: notice, progress: .signingIn
        ))
    }

    @Test
    func fullScreenDrawPaintsTheNoticeBelowTheDetailWithADimHint() throws {
        let text = draw(rows: 24, columns: 60)
        #expect(text.hasPrefix("\u{1B}[?25l\u{1B}[0m\u{1B}[2J\u{1B}[H"))
        #expect(text.contains("mac-mini"))
        let lines = text.components(separatedBy: "\r\n")
        let detail = try #require(lines.firstIndex { $0.contains("signing in") })
        let headline = try #require(lines.firstIndex { $0.contains(notice.headline) })
        #expect(detail < headline)
        let hint = try #require(lines.last)
        #expect(hint.hasPrefix("\u{1B}[2m"))
        #expect(hint.hasSuffix("\(notice.hint)\u{1B}[22m"))
    }

    @Test
    func rowRepaintAddressesAndClearsExactlyOneRow() {
        #expect(renderedText(Renderer.rowData(text: "attempt 3", row: 12, columns: 21)) == "\u{1B}[12;1H\u{1B}[2K      attempt 3")
    }
}

@MainActor
struct ReconnectScreenPresenterTests {
    private final class WriteRecorder {
        var writes: [String] = []
    }

    private func makePresenter() -> (TerminalReconnectScreenPresenter, WriteRecorder) {
        let recorder = WriteRecorder()
        let presenter = TerminalReconnectScreenPresenter(activationDelay: 0)
        presenter.writeOutput = { data, _ in recorder.writes.append(renderedText(data)) }
        return (presenter, recorder)
    }

    private func makeInput(
        phase: AgenTTYReconnectScreenPhase?,
        notice: AgenTTYSSHRetryNotice? = nil,
        progress: SSHClientSession.Progress? = nil
    ) -> AgenTTYReconnectScreenInput {
        AgenTTYReconnectScreenInput(
            phase: phase,
            hostLabel: "mac-mini",
            columns: 60,
            rows: 24,
            isAnimating: false,
            notice: notice,
            progress: progress
        )
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test
    func nothingIsDrawnWhileNoReconnectIsInFlight() async {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: nil))
        await drainMainQueue()

        #expect(!presenter.isPresenting)
        #expect(recorder.writes.isEmpty)
    }

    @Test
    func connectingDrawsTheScreenAfterTheGracePeriod() async {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: .connecting(attempt: 2)))
        #expect(!presenter.isPresenting)
        await drainMainQueue()

        #expect(presenter.isPresenting)
        #expect(recorder.writes.count == 1)
        #expect(recorder.writes.first?.contains("Reconnecting") == true)
        #expect(recorder.writes.first?.contains("mac-mini") == true)
    }

    @Test
    func aFastReconnectNeverFlashesTheScreen() async {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: .connecting(attempt: 1)))
        presenter.update(makeInput(phase: nil))
        await drainMainQueue()

        #expect(!presenter.isPresenting)
        #expect(recorder.writes.isEmpty)
    }

    @Test
    func reconnectingRestoresTheTerminalOnSuccess() async {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: .connecting(attempt: 1)))
        await drainMainQueue()
        presenter.update(makeInput(phase: nil))

        #expect(!presenter.isPresenting)
        #expect(recorder.writes.last == "\u{1B}[0m\u{1B}[2J\u{1B}[H\u{1B}[?25h")
    }

    @Test
    func resizeAndNoticeChangesRedrawTheWholeBlock() async {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: .connecting(attempt: 1)))
        await drainMainQueue()
        var resized = makeInput(phase: .connecting(attempt: 1))
        resized.columns = 100
        presenter.update(resized)
        let notice = AgenTTYSSHRetryNotice(headline: "No network connection", hint: "Waiting for Wi-Fi or cellular.")
        var withNotice = makeInput(phase: .connecting(attempt: 1), notice: notice)
        withNotice.columns = 100
        presenter.update(withNotice)

        #expect(recorder.writes.count == 3)
        #expect(recorder.writes.allSatisfy { $0.contains("\u{1B}[2J") })
        #expect(recorder.writes.last?.contains(notice.headline) == true)
    }

    @Test
    func countdownAndProgressRepaintOnlyTheDetailRow() async throws {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: .connecting(attempt: 1)))
        await drainMainQueue()
        presenter.update(makeInput(phase: .connecting(attempt: 1), progress: .preparingHost))
        presenter.update(makeInput(phase: .waitingToRetry(attempt: 2, retryAt: Date().addingTimeInterval(4))))

        try #require(recorder.writes.count == 3)
        let detail = try #require(recorder.writes[0].components(separatedBy: "\r\n").firstIndex { $0.contains("attempt 1") })
        for repaint in recorder.writes.dropFirst() {
            #expect(repaint.hasPrefix("\u{1B}[\(detail + 1);1H\u{1B}[2K"))
            #expect(!repaint.contains("\n"))
            #expect(!repaint.contains("\u{1B}[2J"))
        }
        #expect(recorder.writes[1].contains("preparing host"))
        #expect(recorder.writes[2].contains("attempt 2"))
        #expect(recorder.writes[2].contains("retry"))
    }

    @Test
    func invalidateDropsTheScreenWithoutWriting() async {
        let (presenter, recorder) = makePresenter()

        presenter.update(makeInput(phase: .connecting(attempt: 1)))
        await drainMainQueue()
        let writesBeforeInvalidate = recorder.writes.count
        presenter.invalidate()

        #expect(!presenter.isPresenting)
        #expect(recorder.writes.count == writesBeforeInvalidate)
    }
}

private func renderedText(_ data: Data) -> String {
    String(decoding: data, as: UTF8.self)
}
