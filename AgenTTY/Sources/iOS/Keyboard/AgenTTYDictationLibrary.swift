import DictationLibrary
import Foundation
import Observation
import UIKit

protocol DictationBackgroundExecution: AnyObject {
    func hold(named name: String, onExpiration: @escaping @MainActor @Sendable () -> Void)
    func release()
}

final class ApplicationBackgroundExecution: DictationBackgroundExecution {
    private var task: UIBackgroundTaskIdentifier = .invalid

    func hold(named name: String, onExpiration: @escaping @MainActor @Sendable () -> Void) {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: onExpiration)
    }

    func release() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

struct DictationAccountFence: Equatable {
    let accountIdentifier: String
    private var confirmed: Bool

    init(accountIdentifier: String, confirmed: Bool) {
        self.accountIdentifier = accountIdentifier
        self.confirmed = confirmed
    }

    mutating func admits(_ session: DictationAccountSession?) -> Bool {
        guard let session else { return !confirmed }
        guard session.accountIdentifier == accountIdentifier else { return false }
        confirmed = true
        return true
    }
}

@MainActor
@Observable
final class AgenTTYDictationLibrary {
    private static let containerIdentifier = AgenTTYBuildConfiguration.cloudKitContainerIdentifier

    static let shared = AgenTTYDictationLibrary(
        defaults: AgenTTYSharedDefaults.store,
        background: ApplicationBackgroundExecution(),
        openStore: AgenTTYDictationLibrary.openApplicationStore
    )
    static let consentKey = "wisprCloneLibraryEnabled"
    private(set) var profile: DictationProfile?
    private(set) var isSavingSettings = false
    private var profileNotice: String?
    private var publicationNotice: String?
    var status: String? {
        let value = [profileNotice, publicationNotice].compactMap { $0 }.joined(separator: "\n")
        return value.isEmpty ? nil : value
    }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let background: any DictationBackgroundExecution
    @ObservationIgnored private let openStore: @MainActor () throws -> DictationLibraryStore
    @ObservationIgnored private var store: DictationLibraryStore?
    @ObservationIgnored private weak var retiredStore: DictationLibraryStore?
    @ObservationIgnored private var opening: Task<DictationLibraryStore, any Error>?
    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private var profileAccount: DictationAccountSession?
    @ObservationIgnored private var settingsTask: Task<Void, Never>?
    @ObservationIgnored private var publications: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeWork = 0
    @ObservationIgnored private var backgroundHeld = false
    @ObservationIgnored private var heldCaptureCount: Int?

    init(defaults: UserDefaults, background: any DictationBackgroundExecution, openStore: @escaping @MainActor () throws -> DictationLibraryStore) {
        self.defaults = defaults
        self.background = background
        self.openStore = openStore
    }

    struct Capture {
        let plan: DictationPlan
        let backend: AgenTTYDictation.Backend
        let writer: DictationCaptureWriter?
        let accountFence: DictationAccountFence?
        let archiveWarning: String?
        fileprivate let store: DictationLibraryStore?
        fileprivate let sealing = DictationOriginalSealing()
    }

    fileprivate enum Seal {
        case sealed
        case empty
        case failed(String)
    }

    private var isEnabled: Bool { defaults.bool(forKey: Self.consentKey) }

    static func localProfile(backend: AgenTTYDictation.Backend) -> DictationProfile {
        DictationProfile(
            archiveEnabled: false,
            preferredModel: backend.libraryIdentifier,
            languages: ["en", "sv"],
            dictionary: TerminalInputRouter.dictationCustomVocabulary,
            cleanupEnabled: false,
            outputLanguage: nil,
            thinkingLevel: "LOW"
        )
    }

    static func capabilities(backend: AgenTTYDictation.Backend) throws -> DictationCapabilities {
        let models: Set<String>
        switch backend {
        case .relayMAITranscribe2: models = [backend.libraryIdentifier]
        case .direct: models = Set(AgenTTYDictation.Model.allCases.map(\.libraryIdentifier))
        }
        var modelOptions = Dictionary(uniqueKeysWithValues: AgenTTYDictation.Model.allCases.map { ($0.libraryIdentifier, $0.libraryOptions) })
        modelOptions[backend.libraryIdentifier] = backend.model.libraryOptions
        return try DictationCapabilities(
            models: models, fallbackModel: backend.libraryIdentifier, supportsCleanup: false,
            modelOptions: modelOptions
        )
    }

    static func heldPlan(backend: AgenTTYDictation.Backend, capabilities: DictationCapabilities) -> DictationPlan {
        var profile = localProfile(backend: backend)
        profile.archiveEnabled = true
        return DictationPlan(unverifiedProfile: profile, context: .terminal, capabilities: capabilities)
    }

    func prepare(backend: AgenTTYDictation.Backend) async throws -> Capture {
        let capabilities = try Self.capabilities(backend: backend)
        let localPlan = DictationPlan(unverifiedProfile: Self.localProfile(backend: backend), context: .terminal, capabilities: capabilities)
        guard isEnabled else {
            profileNotice = nil
            publicationNotice = nil
            return Capture(plan: localPlan, backend: backend, writer: nil, accountFence: nil, archiveWarning: nil, store: nil)
        }
        let store: DictationLibraryStore
        do { store = try await libraryStore() }
        catch {
            let warning = "This recording will not be archived: \(Self.errorMessage(error))"
            publicationNotice = warning
            return Capture(plan: localPlan, backend: backend, writer: nil, accountFence: nil, archiveWarning: warning, store: nil)
        }
        _ = try? await store.refresh()
        await syncProfile(store)
        var plan: DictationPlan
        var fence: DictationAccountFence?
        do {
            plan = try await store.makePlan(context: .terminal, capabilities: capabilities)
            guard case .ready(let snapshot) = await store.profileState() else { throw DictationLibraryError.accountChanged }
            fence = DictationAccountFence(accountIdentifier: snapshot.accountIdentifier, confirmed: plan.accountSession != nil)
        } catch DictationLibraryError.notConfigured {
            plan = localPlan
            profileNotice = "Enable your dictation library in WisprClone first."
        } catch {
            plan = Self.heldPlan(backend: backend, capabilities: capabilities)
            profileNotice = "The shared profile is unavailable. New recordings will remain held on this device until you confirm their ownership."
        }
        var resolvedBackend = try backend.resolvingLibraryModel(plan.effectiveModel)
        if plan.usesFallbackModel {
            profileNotice = "WisprClone’s preferred model is unavailable here. Using \(resolvedBackend.libraryDisplayName)."
        } else if fence != nil {
            profileNotice = "Using \(resolvedBackend.libraryDisplayName) from WisprClone." + (plan.archiveEnabled ? "" : " Archiving is disabled in WisprClone.")
        }
        var writer: DictationCaptureWriter?
        var archiveWarning: String?
        if plan.archiveEnabled {
            do { writer = try await store.beginCapture(plan: plan) }
            catch DictationLibraryError.accountChanged {
                plan = Self.heldPlan(backend: backend, capabilities: capabilities)
                fence = nil
                resolvedBackend = backend
                do { writer = try await store.beginCapture(plan: plan) }
                catch { archiveWarning = "This recording will not be archived: \(Self.errorMessage(error))" }
                profileNotice = "The iCloud account changed. This recording will remain held on this device."
            } catch {
                archiveWarning = "This recording will not be archived: \(Self.errorMessage(error))"
            }
        }
        if let archiveWarning { publicationNotice = archiveWarning }
        return Capture(plan: plan, backend: resolvedBackend, writer: writer, accountFence: fence, archiveWarning: archiveWarning, store: store)
    }

    func accountEvents(for capture: Capture) async -> AsyncStream<DictationAccountSession?>? {
        await capture.store?.accountEvents()
    }

    @discardableResult
    func finishOriginal(_ capture: Capture) async -> String? {
        guard let writer = capture.writer else { return nil }
        guard case .failed(let warning) = await seal(capture, writer: writer).value else { return nil }
        publicationNotice = warning
        return warning
    }

    @discardableResult
    func record(_ capture: Capture, text: String, kind: DictationResultKind, model: String, contextWasUsed: Bool) async -> String? {
        guard let writer = capture.writer, let store = capture.store else { return nil }
        if case .empty = await seal(capture, writer: writer).value { return nil }
        beginWork()
        defer { endWork() }
        do {
            try await store.addResult(DictationResultVersion(
                id: UUID(), captureID: writer.id, createdAt: Date(), kind: kind,
                text: text, model: model, contextWasUsed: contextWasUsed, parentResultID: nil,
                plan: try Self.resultPlan(capture.plan, model: model)
            ))
            requestPublication()
            return nil
        } catch {
            let warning = "The original is retained; this result could not be saved: \(Self.errorMessage(error))"
            publicationNotice = warning
            return warning
        }
    }

    func activate() async {
        guard isEnabled else { return }
        let store: DictationLibraryStore
        do { store = try await libraryStore() }
        catch {
            publicationNotice = "Library sync needs attention: \(Self.errorMessage(error))"
            return
        }
        _ = try? await store.refresh()
        await syncProfile(store)
        requestPublication()
    }

    func deactivate() {
        for task in observers { task.cancel() }
        for task in publications.values { task.cancel() }
        observers = []
        opening?.cancel()
        opening = nil
        if let store { retiredStore = store }
        store = nil
        profile = nil
        profileAccount = nil
        profileNotice = nil
        publicationNotice = nil
        heldCaptureCount = nil
    }

    func refreshProfile() async {
        guard isEnabled, let store = try? await libraryStore() else { return }
        _ = try? await store.refresh()
        await syncProfile(store)
    }

    private func seal(_ capture: Capture, writer: DictationCaptureWriter) -> Task<Seal, Never> {
        if let sealing = capture.sealing.task { return sealing }
        beginWork()
        let sealing = Task {
            defer { endWork() }
            do {
                _ = try await writer.finish()
                requestPublication()
                return Seal.sealed
            } catch DictationLibraryError.noAudio {
                EsmaLog.terminal.notice("dictation library capture ended without audio")
                requestPublication()
                return .empty
            } catch {
                return .failed("The original recording needs recovery: \(Self.errorMessage(error))")
            }
        }
        capture.sealing.task = sealing
        return sealing
    }

    private func requestPublication() {
        guard isEnabled, let store else { return }
        let id = UUID()
        beginWork()
        publications[id] = Task {
            defer {
                publications[id] = nil
                endWork()
            }
            _ = try? await store.publishPending()
        }
    }

    private func beginWork() {
        activeWork += 1
        guard !backgroundHeld else { return }
        backgroundHeld = true
        background.hold(named: "AgenTTY Dictation Library") { [weak self] in
            self?.backgroundExpired()
        }
    }

    private func endWork() {
        activeWork -= 1
        guard activeWork == 0, backgroundHeld else { return }
        backgroundHeld = false
        background.release()
    }

    private func backgroundExpired() {
        EsmaLog.terminal.notice("dictation library background time expired publications=\(self.publications.count, privacy: .public)")
        guard backgroundHeld else { return }
        backgroundHeld = false
        background.release()
    }

    private func observe(_ outcome: DictationPublicationOutcome) {
        let milliseconds = Int(outcome.duration / .milliseconds(1))
        let nextAttempt = outcome.nextAttempt.map { String(Int($0 / .seconds(1))) } ?? "none"
        if let error = outcome.error {
            EsmaLog.terminal.error(
                "dictation library publication failed trigger=\(String(describing: outcome.trigger), privacy: .public) duration_ms=\(milliseconds, privacy: .public) error=\(String(describing: error), privacy: .public) next_attempt_s=\(nextAttempt, privacy: .public)"
            )
            publicationNotice = "Library sync needs attention: \(Self.errorMessage(error))"
            return
        }
        guard let status = outcome.status else { return }
        if !status.failures.isEmpty {
            let failures = status.failures.map { "\($0.captureID.uuidString):\(String(describing: $0.error))" }.joined(separator: ",")
            EsmaLog.terminal.error(
                "dictation library publication capture failures trigger=\(String(describing: outcome.trigger), privacy: .public) duration_ms=\(milliseconds, privacy: .public) pending=\(status.pendingCaptureCount, privacy: .public) failures=[\(failures, privacy: .public)] next_attempt_s=\(nextAttempt, privacy: .public)"
            )
        }
        if heldCaptureCount != status.heldCaptureCount, heldCaptureCount != nil || status.heldCaptureCount > 0 {
            EsmaLog.terminal.notice(
                "dictation library held captures changed from=\(self.heldCaptureCount.map(String.init) ?? "unknown", privacy: .public) to=\(status.heldCaptureCount, privacy: .public) unverified=\(status.unverifiedCaptureCount, privacy: .public)"
            )
        }
        heldCaptureCount = status.heldCaptureCount
        publicationNotice = status.heldCaptureCount > 0 ? "\(status.heldCaptureCount) recording(s) are held on this device until their ownership is resolved." : nil
    }

    private func syncProfile(_ store: DictationLibraryStore) async {
        let session = store.accountSession()
        if case .ready(let snapshot) = await store.profileState(), snapshot.accountIdentifier == session?.accountIdentifier {
            profile = snapshot.profile
            profileAccount = session
        } else {
            profile = nil
            profileAccount = nil
        }
    }

    func setPreferredModel(_ model: AgenTTYDictation.Model) {
        guard !isSavingSettings, let account = profileAccount, isEnabled else { return }
        isSavingSettings = true
        settingsTask = Task {
            defer { isSavingSettings = false; settingsTask = nil }
            do {
                let store = try await libraryStore()
                try store.validateAccountSession(account)
                guard let snapshot = try await store.refresh(), snapshot.accountIdentifier == account.accountIdentifier else {
                    throw DictationLibraryError.profileUnavailable
                }
                try store.validateAccountSession(account)
                var value = snapshot.profile
                value.preferredModel = model.libraryIdentifier
                try await store.saveProfile(value, session: account)
                try store.validateAccountSession(account)
                profileAccount = account
                profile = value
            } catch { profileNotice = "Shared settings could not be saved: \(Self.errorMessage(error))" }
        }
    }

    struct RecoverySnapshot {
        let captures: [DictationHeldCapture]
        let otherAccountCount: Int
        let account: DictationAccountSession?
        let canAdopt: Bool
        let publication: DictationPublicationStatus
        let notice: String?
    }

    func recoverySnapshot() async throws -> RecoverySnapshot {
        let store = try await libraryStore()
        var notice: String?
        do { _ = try await store.refresh() }
        catch { notice = Self.errorMessage(error) }
        let account = store.accountSession()
        let held = try await store.heldCaptures()
        let publication = try await store.status()
        var archiveEnabled = false
        if case .ready(let snapshot) = await store.profileState() { archiveEnabled = snapshot.profile.archiveEnabled }
        if let account { try store.validateAccountSession(account) }
        return RecoverySnapshot(
            captures: held.filter { $0.reason == .unverifiedPlan },
            otherAccountCount: held.filter { $0.reason == .otherAccount }.count,
            account: account,
            canAdopt: account != nil && archiveEnabled && isEnabled,
            publication: publication, notice: notice
        )
    }

    func adoptHeldCapture(id: UUID, account: DictationAccountSession) async throws {
        let store = try await libraryStore()
        try store.validateAccountSession(account)
        guard case .ready(let snapshot) = await store.profileState(), snapshot.profile.archiveEnabled else {
            throw DictationLibraryError.archiveDisabled
        }
        try await store.reconcileHeldCapture(id: id, session: account)
        requestPublication()
    }

    func freeUploadedLocalAudio(account: DictationAccountSession, cutoff: Date) async throws -> DictationReleaseReport {
        let store = try await libraryStore()
        return try await store.releasePublishedOriginals(finishedBefore: cutoff, session: account)
    }

    private static func resultPlan(_ capturePlan: DictationPlan, model: String) throws -> DictationPlan {
        guard model != capturePlan.effectiveModel else { return capturePlan }
        let profile = DictationProfile(
            archiveEnabled: true, preferredModel: capturePlan.preferredModel, languages: capturePlan.languages,
            dictionary: capturePlan.dictionary, cleanupEnabled: false, outputLanguage: nil,
            thinkingLevel: capturePlan.thinkingLevel
        )
        let options: [String: String]
        if model == AgenTTYDictation.Backend.relayMAITranscribe2.batchLibraryIdentifier {
            options = AgenTTYDictation.Model.azureMAITranscribe2.libraryOptions
        } else {
            options = AgenTTYDictation.Model.allCases.first {
                $0.libraryIdentifier == model || $0.batchLibraryIdentifier == model
            }?.libraryOptions ?? [:]
        }
        return DictationPlan(unverifiedProfile: profile, context: .terminal, capabilities: try DictationCapabilities(
            models: [model], fallbackModel: model, supportsCleanup: false, modelOptions: [model: options]
        ))
    }

    deinit {
        settingsTask?.cancel()
        opening?.cancel()
        for task in observers { task.cancel() }
        for task in publications.values { task.cancel() }
    }

    private static func errorMessage(_ error: any Error) -> String {
        if case DictationLibraryError.capacityExceeded = error {
            return "The 512 MiB library storage limit is full. Pending originals have been retained."
        }
        if case DictationLibraryError.accountChanged = error { return "The iCloud account changed." }
        if case DictationLibraryError.accountUnavailable = error { return "The iCloud account could not be confirmed." }
        if case DictationLibraryError.noAudio = error { return "No microphone audio was saved." }
        return error.localizedDescription
    }

    private func libraryStore() async throws -> DictationLibraryStore {
        guard isEnabled else { throw DictationLibraryError.archiveDisabled }
        let opening = self.opening ?? open()
        self.opening = opening
        do { return try await opening.value }
        catch {
            if self.opening == opening { self.opening = nil }
            throw error
        }
    }

    private func open() -> Task<DictationLibraryStore, any Error> {
        Task {
            let store = try retiredStore ?? openStore()
            let outcomes = await store.publicationOutcomes()
            let accounts = await store.accountEvents()
            try Task.checkCancellation()
            observe(outcomes: outcomes, accounts: accounts, of: store)
            self.store = store
            return store
        }
    }

    private func observe(outcomes: AsyncStream<DictationPublicationOutcome>, accounts: AsyncStream<DictationAccountSession?>, of store: DictationLibraryStore) {
        observers = [
            Task { [weak self] in
                for await outcome in outcomes { self?.observe(outcome) }
            },
            Task { [weak self] in
                for await _ in accounts { await self?.syncProfile(store) }
            },
        ]
    }

    private static func openApplicationStore() throws -> DictationLibraryStore {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "DictationLibrary", directoryHint: .isDirectory)
        guard let source = Bundle.main.bundleIdentifier else { throw DictationLibraryError.invalidConfiguration }
        return try DictationLibraryStore(
            directory: directory, source: source,
            capacityBytes: 512 * 1_024 * 1_024,
            containerIdentifier: containerIdentifier
        )
    }
}

fileprivate final class DictationOriginalSealing {
    var task: Task<AgenTTYDictationLibrary.Seal, Never>?
}

extension AgenTTYDictation.Backend {
    nonisolated var libraryIdentifier: String {
        switch self {
        case .relayMAITranscribe2: "agentty-relay/MAI-Transcribe-2/progressive"
        case .direct(let model): model.libraryIdentifier
        }
    }

    nonisolated var batchLibraryIdentifier: String {
        switch self {
        case .relayMAITranscribe2: "agentty-relay/MAI-Transcribe-2/batch"
        case .direct(let model): model.batchLibraryIdentifier
        }
    }

    nonisolated var libraryDisplayName: String {
        switch self {
        case .relayMAITranscribe2: "MAI-Transcribe-2"
        case .direct(let model): model.displayName
        }
    }

    nonisolated func resolvingLibraryModel(_ identifier: String) throws -> Self {
        switch self {
        case .relayMAITranscribe2: return .relayMAITranscribe2
        case .direct:
            guard let model = AgenTTYDictation.Model.allCases.first(where: { $0.libraryIdentifier == identifier }) else {
                throw AgenTTYDictation.ConfigurationError.invalidModelSelection(identifier)
            }
            return .direct(model)
        }
    }
}

extension AgenTTYDictation.Model {
    nonisolated var libraryIdentifier: String {
        switch self {
        case .elevenLabsScribeV2Realtime: "elevenlabs/scribe_v2_realtime/realtime"
        case .elevenLabsScribeV2: "elevenlabs/scribe_v2/batch"
        case .openAIGPT4oMiniTranscribe: "openai/gpt-4o-mini-transcribe-2025-12-15/batch"
        case .openAIGPT4oTranscribe: "openai/gpt-4o-transcribe/batch"
        case .openAIWhisper1: "openai/whisper-1/batch"
        case .openAIRealtimeWhisper: "openai/gpt-realtime-whisper/realtime"
        case .openAIGPT4oTranscribeRealtime: "openai/gpt-4o-transcribe/realtime"
        case .openAIGPT4oMiniTranscribeRealtime: "openai/gpt-4o-mini-transcribe/realtime"
        case .gemini31Pro: "google/gemini-3.1-pro-preview/batch"
        case .gemini35Flash: "google/gemini-3.5-flash/batch"
        case .gemini35TranscribeSmart: "google/gemini-3.5-transcribe/batch"
        case .gemini35TranscribeVerbatim: "google/gemini-3.5-transcribe/batch?mode=verbatim"
        case .gemini35TranscribeLiveSmart: "google/gemini-3.5-transcribe-live/realtime"
        case .gemini35TranscribeLiveVerbatim: "google/gemini-3.5-transcribe-live/realtime?mode=verbatim"
        case .assemblyAIUniversal35Pro: "assemblyai/universal-3-5-pro+universal-2/batch"
        case .assemblyAIUniversal35ProRealtime: "assemblyai/universal-3-5-pro/realtime"
        case .azureMAITranscribe2: "azure/MAI-Transcribe-2/progressive"
        }
    }

    nonisolated var libraryOptions: [String: String] {
        switch self {
        case .gemini31Pro, .gemini35Flash: ["thinking_level": "LOW", "output_mode": "terminal-context-conditioned"]
        case .gemini35TranscribeSmart, .gemini35TranscribeLiveSmart: ["mode": "smart"]
        case .gemini35TranscribeVerbatim, .gemini35TranscribeLiveVerbatim: ["mode": "verbatim"]
        case .azureMAITranscribe2: ["transcribeStyle": "clean"]
        case .openAIRealtimeWhisper: ["transcription_delay": "high", "turn_detection": "disabled", "noise_reduction": "near_field"]
        case .openAIGPT4oTranscribeRealtime, .openAIGPT4oMiniTranscribeRealtime: ["turn_detection": "semantic_vad_low", "noise_reduction": "near_field"]
        default: [:]
        }
    }

    nonisolated var batchLibraryIdentifier: String {
        switch self {
        case .elevenLabsScribeV2Realtime: AgenTTYDictation.Model.elevenLabsScribeV2.libraryIdentifier
        case .openAIRealtimeWhisper, .openAIGPT4oMiniTranscribeRealtime: AgenTTYDictation.Model.openAIGPT4oMiniTranscribe.libraryIdentifier
        case .openAIGPT4oTranscribeRealtime: AgenTTYDictation.Model.openAIGPT4oTranscribe.libraryIdentifier
        case .gemini35TranscribeLiveSmart: AgenTTYDictation.Model.gemini35TranscribeSmart.libraryIdentifier
        case .gemini35TranscribeLiveVerbatim: AgenTTYDictation.Model.gemini35TranscribeVerbatim.libraryIdentifier
        case .assemblyAIUniversal35ProRealtime: AgenTTYDictation.Model.assemblyAIUniversal35Pro.libraryIdentifier
        case .azureMAITranscribe2: "azure/MAI-Transcribe-2/batch"
        default: libraryIdentifier
        }
    }
}
