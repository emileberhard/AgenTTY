import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import Testing
@testable import AgenTTY_iOS

@Suite("Dictation library publication", .timeLimit(.minutes(1)))
@MainActor
struct DictationLibraryPublicationTests {
    @Test
    func launchPassRecoversAndPublishesAnInterruptedCapture() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanUp() }
        do {
            let store = try fixture.makeStore()
            _ = try await store.refresh()
            let capabilities = try AgenTTYDictationLibrary.capabilities(backend: .relayMAITranscribe2)
            let plan = try await store.makePlan(context: .terminal, capabilities: capabilities)
            let writer = try await store.beginCapture(plan: plan)
            try appendAudio(to: writer)
        }

        let store = try fixture.makeStore()
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        let library = fixture.library(store)
        await library.activate()

        let outcome = try #require(await outcomes.next())
        #expect(outcome.trigger == .request)
        #expect(outcome.error == nil)
        #expect(outcome.status?.pendingCaptureCount == 0)
        #expect(outcome.status?.failures.isEmpty == true)
        #expect(await fixture.cloud.writes == [["DictationCapture", "DictationOriginalChunk"]])
    }

    @Test
    func captureBeforeVerificationStaysPendingUntilTheStoreRetries() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.makeStore().refresh()
        await fixture.cloud.setReachable(false)
        let retries = RetryGate()
        let store = try fixture.makeStore(schedule: retries.schedule)
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        let library = fixture.library(store)

        let capture = try await library.prepare(backend: .relayMAITranscribe2)
        let writer = try #require(capture.writer)
        #expect(capture.plan.accountSession == nil)
        #expect(try await store.ownership(ofCapture: writer.id) == .awaitingVerification)
        try appendAudio(to: writer)
        await library.finishOriginal(capture)
        await library.record(capture, text: "Synthetic result", kind: .providerOutput, model: capture.backend.libraryIdentifier, contextWasUsed: false)
        await fixture.background.idle()

        let waiting = try await store.status()
        #expect(waiting.pendingCaptureCount == 1)
        #expect(waiting.heldCaptureCount == 0)
        let failed = try #require(await outcomes.next())
        #expect(failed.trigger == .request)
        #expect(failed.error == .accountUnavailable)
        #expect(failed.nextAttempt != nil)

        await fixture.cloud.setReachable(true)
        await retries.open()
        var requests = 1
        var published = try #require(await outcomes.next())
        while published.trigger == .request {
            requests += 1
            published = try #require(await outcomes.next())
        }
        #expect(requests <= 2)
        #expect(published.trigger == .retry)
        #expect(published.error == nil)
        #expect(published.status?.pendingCaptureCount == 0)
        #expect(published.status?.heldCaptureCount == 0)
        #expect(try await store.ownership(ofCapture: writer.id) == .current)
        #expect(await fixture.cloud.writes == [["DictationCapture", "DictationOriginalChunk", "DictationResultVersion"]])
        var fence = try #require(capture.accountFence)
        let confirmed = fence.admits(store.accountSession())
        #expect(confirmed)
        #expect(fixture.background.holds >= 1)
        #expect(fixture.background.holds == fixture.background.releases)
    }

    @Test
    func backgroundExpiryLetsTheRequestedPassFinish() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanUp() }
        let store = try fixture.makeStore()
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        let library = fixture.library(store)
        await library.activate()
        _ = await outcomes.next()

        let capture = try await library.prepare(backend: .relayMAITranscribe2)
        try appendAudio(to: try #require(capture.writer))
        await fixture.cloud.holdNextCreate()
        await library.finishOriginal(capture)
        await library.record(capture, text: "Synthetic result", kind: .providerOutput, model: capture.backend.libraryIdentifier, contextWasUsed: false)
        await fixture.cloud.waitUntilHeld()
        #expect(fixture.background.holds == fixture.background.releases + 1)
        fixture.background.expire()
        #expect(fixture.background.holds == fixture.background.releases)
        await fixture.cloud.release()

        let outcome = try #require(await outcomes.next())
        #expect(outcome.error == nil)
        #expect(outcome.status?.pendingCaptureCount == 0)
        #expect(await fixture.cloud.writes == [["DictationCapture", "DictationOriginalChunk", "DictationResultVersion"]])
    }

    @Test
    func dictationWithoutAudioLeavesNothingBehind() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanUp() }
        let store = try fixture.makeStore()
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        let library = fixture.library(store)

        let capture = try await library.prepare(backend: .relayMAITranscribe2)
        let writer = try #require(capture.writer)
        #expect(try await store.ownership(ofCapture: writer.id) == .current)
        await library.finishOriginal(capture)
        await library.record(capture, text: "cancelled", kind: .failure, model: capture.backend.libraryIdentifier, contextWasUsed: false)
        _ = await outcomes.next()
        await fixture.background.idle()

        #expect(try await store.ownership(ofCapture: writer.id) == .unknown)
        #expect(try await store.status().failures.isEmpty)
    }

    @Test
    func anUnavailableProfileArchivesNothing() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanUp() }
        await fixture.cloud.setReachable(false)
        let store = try fixture.makeStore()
        let library = fixture.library(store)

        let capture = try await library.prepare(backend: .relayMAITranscribe2)
        #expect(capture.writer == nil)
        #expect(!capture.plan.archiveEnabled)
        let status = try await store.status()
        #expect(status.pendingCaptureCount == 0)
        #expect(status.heldCaptureCount == 0)
    }

    @Test
    func theSyncToggleWritesArchivingToTheSharedProfile() async throws {
        let fixture = LibraryFixture()
        defer { fixture.cleanUp() }
        let library = fixture.library(try fixture.makeStore())
        await library.refreshProfile()
        #expect(library.profile?.archiveEnabled == true)

        library.setArchiveEnabled(false)
        for await saving in Observations({ @MainActor in library.isSavingSettings }) where !saving { break }
        #expect(await fixture.cloud.savedProfiles.last?.archiveEnabled == false)
        #expect(library.profile?.archiveEnabled == false)
        #expect(library.profile?.preferredModel == AgenTTYDictation.Backend.relayMAITranscribe2.libraryIdentifier)
    }

    private func appendAudio(to writer: DictationCaptureWriter) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        audio.frameLength = 4_800
        guard let samples = unsafe audio.floatChannelData?[0] else {
            Issue.record("The synthetic buffer has no float channel")
            return
        }
        for index in 0..<4_800 { unsafe samples[index] = Float(sin(Double(index) * 0.1)) * 0.2 }
        try writer.configure(format: format)
        writer.append(audio)
    }
}

@MainActor
private struct LibraryFixture {
    let root = URL.temporaryDirectory.appending(path: "DictationLibraryPublicationTests.\(UUID().uuidString)", directoryHint: .isDirectory)
    let cloud = FixtureCloud()
    let background = FixtureBackground()

    func makeStore(schedule: PublicationSchedule? = nil) throws -> DictationLibraryStore {
        try DictationLibraryStore(directory: root, source: "synthetic", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud, schedule: schedule, resultWindow: .seconds(10))
    }

    func library(_ store: DictationLibraryStore) -> AgenTTYDictationLibrary {
        AgenTTYDictationLibrary(background: background, openStore: { store })
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class FixtureBackground: DictationBackgroundExecution {
    private(set) var holds = 0
    private(set) var releases = 0
    private var held = false
    private var expiration: (@MainActor @Sendable () -> Void)?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func hold(named name: String, onExpiration: @escaping @MainActor @Sendable () -> Void) {
        holds += 1
        held = true
        expiration = onExpiration
    }

    func expire() { expiration?() }

    func release() {
        releases += 1
        held = false
        expiration = nil
        for waiter in waiters { waiter.resume() }
        waiters = []
    }

    func idle() async {
        guard held else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor RetryGate {
    private var isOpen = false
    private var sleepers: [CheckedContinuation<Void, Never>] = []

    nonisolated var schedule: PublicationSchedule {
        PublicationSchedule(sleep: { _ in await self.sleep() }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
    }

    func open() {
        isOpen = true
        for sleeper in sleepers { sleeper.resume() }
        sleepers = []
    }

    private func sleep() async {
        guard !isOpen else { return }
        await withCheckedContinuation { sleepers.append($0) }
    }
}

private actor FixtureCloud: LibraryCloud {
    private static let profile = DictationProfile(
        archiveEnabled: true, preferredModel: AgenTTYDictation.Backend.relayMAITranscribe2.libraryIdentifier,
        languages: ["en"], dictionary: [], cleanupEnabled: false, outputLanguage: nil, thinkingLevel: "LOW"
    )
    private var reachable = true
    private var holdsNextCreate = false
    private var heldCreate: CheckedContinuation<Void, Never>?
    private var createWaiter: CheckedContinuation<Void, Never>?
    private(set) var writes: [[String]] = []
    private(set) var savedProfiles: [DictationProfile] = []

    func setReachable(_ value: Bool) { reachable = value }
    func holdNextCreate() { holdsNextCreate = true }

    func waitUntilHeld() async {
        guard heldCreate == nil else { return }
        await withCheckedContinuation { createWaiter = $0 }
    }

    func release() {
        heldCreate?.resume()
        heldCreate = nil
    }

    func accountIdentifier() throws -> String? {
        try requireNetwork()
        return "synthetic-account"
    }

    func profile() throws -> DictationProfile? {
        try requireNetwork()
        return Self.profile
    }

    func saveProfile(_ profile: DictationProfile) throws {
        try requireNetwork()
        savedProfiles.append(profile)
    }

    func create(_ records: [CKRecord]) async throws {
        try requireNetwork()
        if holdsNextCreate {
            holdsNextCreate = false
            await withCheckedContinuation { continuation in
                heldCreate = continuation
                createWaiter?.resume()
                createWaiter = nil
            }
        }
        try Task.checkCancellation()
        writes.append(records.map(\.recordType).sorted())
    }

    func missing(_ ids: [CKRecord.ID]) -> Set<CKRecord.ID> { [] }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) -> [CKRecord.ID: CKRecord] { [:] }
    func changes(since token: Data?, desiredKeys: [String]) -> LibraryCloudPage {
        LibraryCloudPage(records: [], deletedCount: 0, token: Data(), moreComing: false)
    }
    func originalChunk(_ id: CKRecord.ID) throws -> Data { throw DictationLibraryError.invalidRecord(id.recordName) }

    private func requireNetwork() throws {
        guard reachable else { throw CKError(.networkUnavailable) }
    }
}
