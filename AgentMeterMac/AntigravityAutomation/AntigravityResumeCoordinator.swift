import Foundation
import Combine
import AgentMeterCore

/// Single owner of Antigravity CLI monitoring, scheduling, durable transitions, and launch entry points.
@MainActor
final class AntigravityResumeCoordinator: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var candidates: [AntigravityResumeCandidate] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isSending = false
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var scanIncomplete = false
    @Published private(set) var directoryAvailable = false
    @Published private(set) var storageFailed = false
    @Published private(set) var checks: [String: AntigravityResumeCheck] = [:]
    @Published private(set) var nextChecks: [String: Date] = [:]
    @Published private(set) var notificationPermissionDenied = false
    @Published private(set) var manualError: String?
    @Published private(set) var recentAttempts: [AntigravityCLIResumeAttemptStore.Summary] = []
    @Published private(set) var historyWarning = false

    let sender: AntigravityCLIResumeController

    static let enabledKey = "antigravityCLIAutomaticResumeEnabled"
    private static let introductionKey = "antigravityCLIResumeIntroductionSeen"

    private let defaults: UserDefaults
    private let home: URL
    private let store: AntigravityMonitorCheckpointStore
    private let attemptStore: AntigravityCLIResumeAttemptStore
    private let fetchQuota: @Sendable () async throws -> MacAntigravityQuota
    private let resolveExecutable: @Sendable () async throws -> URL
    private let readSummary: @Sendable (URL, String) throws -> AntigravityCLISummaryRecord
    private let isUnlocked: @Sendable (URL, String) -> Bool
    private let nowProvider: () -> Date
    private let notifications = AntigravityResumeNotifications()
    private let notificationsEnabled: Bool

    private var checkpoint: AntigravityMonitorCheckpoint
    private var generation: UInt64 = 0
    private var requiresSave = false
    private var worker: Task<AntigravityMonitorScan, Never>?
    private var timer: Task<Void, Never>?
    private var notificationTimer: Task<Void, Never>?
    private var senderChanges: AnyCancellable?
    private var flushingNotifications = false

    var isBusy: Bool { isScanning || isSending }
    var pending: [AntigravityResumeCandidate] { checkpoint.queue.pendingInOrder }
    var hasSeenIntroduction: Bool { defaults.bool(forKey: Self.introductionKey) }

    var overallStatus: String {
        if storageFailed { return L10n.string("需要处理") }
        if !enabled { return L10n.string("已暂停") }
        if candidates.contains(where: { [.uncertain, .failed].contains($0.state) }) {
            return L10n.string("需要处理")
        }
        if checks.values.contains(where: { if case .blocked = $0 { return true }; return false }) {
            return L10n.string("需要处理")
        }
        if checks.values.contains(where: { if case .waiting = $0 { return true }; return false }) {
            return L10n.string("等待额度")
        }
        return L10n.string("正在监测")
    }

    init(
        defaults: UserDefaults = .standard,
        home: URL = AntigravityCLILocalPaths.home,
        storeURL: URL = AntigravityCLILocalPaths.checkpoint,
        attemptsDirectory: URL? = nil,
        now: @escaping () -> Date = Date.init,
        notificationsEnabled: Bool = true,
        fetchQuota: @escaping @Sendable () async throws -> MacAntigravityQuota = { try await MacAntigravityCLI().fetch() },
        resolveExecutable: @escaping @Sendable () async throws -> URL = { try await MacAntigravityCLI().resolveResumeExecutable() },
        readSummary: @escaping @Sendable (URL, String) throws -> AntigravityCLISummaryRecord = {
            try AntigravityCLISummaryIndex.read(home: $0, conversationID: $1)
        },
        isUnlocked: @escaping @Sendable (URL, String) -> Bool = {
            AntigravityCLIPresenceLock.isUnlocked(home: $0, conversationID: $1)
        },
        sender: AntigravityCLIResumeController? = nil
    ) {
        self.defaults = defaults
        self.home = home.standardizedFileURL
        self.nowProvider = now
        self.notificationsEnabled = notificationsEnabled
        self.fetchQuota = fetchQuota
        self.resolveExecutable = resolveExecutable
        self.readSummary = readSummary
        self.isUnlocked = isUnlocked
        self.sender = sender ?? AntigravityCLIResumeController()
        let attemptsURL = attemptsDirectory ?? storeURL.deletingLastPathComponent().appendingPathComponent("resume-attempts", isDirectory: true)
        self.attemptStore = AntigravityCLIResumeAttemptStore(directory: attemptsURL)
        self.store = AntigravityMonitorCheckpointStore(url: storeURL)
        self.enabled = defaults.bool(forKey: Self.enabledKey)
        self.checkpoint = AntigravityMonitorCheckpoint(homePath: self.home.path, monitoringSince: now())

        do {
            if var saved = try store.load(), saved.homePath == checkpoint.homePath {
                let original = saved
                saved.queue.recoverAfterRestart()
                requiresSave = saved != original
                checkpoint = saved
                candidates = saved.queue.candidates
            }
        } catch {
            storageFailed = true
            enabled = false
            defaults.set(false, forKey: Self.enabledKey)
        }
        senderChanges = self.sender.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func start() {
        guard timer == nil else { return }
        notificationTimer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.flushNotifications()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    deinit {
        timer?.cancel()
        notificationTimer?.cancel()
        worker?.cancel()
    }

    private func tick() async {
        let now = nowProvider()
        if requiresSave {
            guard persist(checkpoint) else { return }
        }
        if enabled, !isBusy, lastCheckedAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
            await poll(now: now)
        } else if enabled, !isBusy, nextChecks.values.contains(where: { $0 <= now }) {
            await checkPending(now: now)
        }
        await flushNotifications()
    }

    func setEnabled(_ value: Bool, now: Date? = nil) {
        guard value != enabled, !(value && storageFailed) else { return }
        let timestamp = now ?? nowProvider()
        generation &+= 1
        worker?.cancel()

        var next = checkpoint
        if value {
            next.monitoringSince = timestamp
            next.baselineComplete = false
            next.cursors = [:]
        }
        guard persist(next) else { return }
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        checks = [:]
        nextChecks = [:]
        lastCheckedAt = nil
        if value {
            defaults.set(true, forKey: Self.introductionKey)
            Task { [weak self] in
                guard let self else { return }
                if self.notificationsEnabled {
                    await self.notifications.requestPermission()
                    self.notificationPermissionDenied = self.notifications.permissionDenied
                }
                await self.poll()
            }
        }
    }

    func cancel(id: String) {
        guard !isSending else { return }
        generation &+= 1
        worker?.cancel()
        var next = checkpoint
        next.queue.cancel(id: id)
        if persist(next) {
            checks[id] = nil
            nextChecks[id] = nil
        }
    }

    func recheck() async {
        nextChecks = [:]
        await poll()
    }

    func sourceForCandidate(_ candidate: AntigravityResumeCandidate) -> URL? {
        guard !storageFailed else { return nil }
        let url = AntigravityCLILocalPaths.transcriptURL(home: home, conversationID: candidate.conversationID)
        let brainRoot = home.appendingPathComponent("brain", isDirectory: true).resolvingSymlinksInPath().path + "/"
        guard url.resolvingSymlinksInPath().path.hasPrefix(brainRoot),
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return url
    }

    func poll(now: Date? = nil) async {
        let timestamp = now ?? nowProvider()
        guard enabled, !storageFailed, !isBusy else { return }
        isScanning = true
        let requestedGeneration = generation
        let input = checkpoint
        let task = Task.detached(priority: .utility) {
            AntigravityCLIIncrementalMonitor().scan(input, now: timestamp)
        }
        worker = task
        var result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        isScanning = false
        worker = nil
        guard !Task.isCancelled, enabled, generation == requestedGeneration else { return }
        result.checkpoint.notifications = checkpoint.notifications
        guard persist(result.checkpoint) else { return }
        lastCheckedAt = timestamp
        scanIncomplete = result.incomplete
        directoryAvailable = result.directoryAvailable
        let liveIDs = Set(pending.map(\.id))
        checks = checks.filter { liveIDs.contains($0.key) }
        nextChecks = nextChecks.filter { liveIDs.contains($0.key) }
        for candidate in pending {
            enqueue(candidate.id, kind: "detected", now: timestamp)
        }
        await checkPending(now: timestamp)
    }

    private struct Prepared {
        let executable: URL
        let target: AntigravityCLIQueueTarget
        let workspaceURL: URL
        let quota: AntigravityResumeQuota
        let checkedAt: Date
    }

    private enum PrepareResult {
        case blocked(AntigravityResumeBlockReason)
        case waiting(Date?)
        case ready(Prepared)
    }

    private func prepare(candidate: AntigravityResumeCandidate, source: URL, now: Date) async -> PrepareResult {
        let target: AntigravityCLIQueueTarget
        do {
            target = try AntigravityCLIQueueTarget.read(transcriptURL: source, conversationID: candidate.conversationID, now: now)
            guard target.failedStepIndex == candidate.failedStepIndex,
                  abs(target.failedAt.timeIntervalSince(candidate.detectedAt)) < 1 else {
                return .blocked(.sessionChanged)
            }
        } catch {
            return .blocked(.sessionChanged)
        }

        let summary: AntigravityCLISummaryRecord
        do {
            summary = try readSummary(home, candidate.conversationID)
        } catch {
            return .blocked(.sessionIndexUnavailable)
        }

        guard let workspacePath = summary.workspacePath ?? candidate.workspacePath,
              !workspacePath.isEmpty else {
            return .blocked(.workspaceUnavailable)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workspacePath, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return .blocked(.workspaceUnavailable)
        }
        let workspaceURL = URL(fileURLWithPath: workspacePath, isDirectory: true)

        let unlocked = isUnlocked(home, candidate.conversationID)
        let session = AntigravityResumeSessionEvidence(
            conversationID: candidate.conversationID,
            latestStepIndex: summary.latestStepIndex,
            isIdle: summary.isIdle,
            isArchived: summary.isArchived,
            isTopLevel: summary.isTopLevel,
            isUnlocked: unlocked,
            observedAt: now
        )

        if !session.isTopLevel { return .blocked(.sessionSubagent) }
        if session.isArchived { return .blocked(.sessionArchived) }
        if !session.isUnlocked { return .blocked(.sessionLocked) }
        if !session.isIdle { return .blocked(.sessionActive) }
        if session.latestStepIndex != candidate.failedStepIndex { return .blocked(.sessionChanged) }

        let executable: URL
        do {
            executable = try await resolveExecutable()
        } catch let failure as MacAntigravityFailure {
            return .blocked(blockReason(for: failure))
        } catch {
            return .blocked(.cliUnavailable)
        }

        let fetchedQuota: MacAntigravityQuota
        do {
            fetchedQuota = try await fetchQuota()
        } catch let failure as MacAntigravityFailure {
            return .blocked(blockReason(for: failure))
        } catch {
            return .blocked(.quotaUnknown)
        }

        let evalNow = nowProvider()
        let resumeQuota = fetchedQuota.resumeQuota
        let effectiveCandidate = AntigravityResumeCandidate(
            conversationID: candidate.conversationID,
            failedStepIndex: candidate.failedStepIndex,
            detectedAt: candidate.detectedAt,
            projectName: candidate.projectName ?? summary.projectName,
            workspacePath: workspacePath,
            modelName: candidate.modelName ?? target.modelName
        )
        let refreshedSession = AntigravityResumeSessionEvidence(
            conversationID: session.conversationID,
            latestStepIndex: session.latestStepIndex,
            isIdle: session.isIdle,
            isArchived: session.isArchived,
            isTopLevel: session.isTopLevel,
            isUnlocked: session.isUnlocked,
            observedAt: evalNow
        )

        switch AntigravityResumePolicy.evaluate(effectiveCandidate, quota: resumeQuota, session: refreshedSession, now: evalNow) {
        case .blocked(let reason):
            return .blocked(reason)
        case .waiting(let date):
            return .waiting(date)
        case .ready:
            return .ready(
                Prepared(
                    executable: executable,
                    target: target,
                    workspaceURL: workspaceURL,
                    quota: resumeQuota,
                    checkedAt: evalNow
                )
            )
        }
    }

    func checkPending(now: Date? = nil) async {
        let timestamp = now ?? nowProvider()
        guard enabled, !storageFailed, !isBusy else { return }
        isScanning = true
        defer { isScanning = false }
        let requestedGeneration = generation

        for candidate in pending {
            guard enabled, generation == requestedGeneration, !storageFailed, !Task.isCancelled else { break }
            if let next = nextChecks[candidate.id], next > timestamp { continue }
            checks[candidate.id] = .checking

            guard let source = sourceForCandidate(candidate) else {
                checks[candidate.id] = .blocked(.sourceUnavailable)
                nextChecks[candidate.id] = timestamp.addingTimeInterval(60)
                continue
            }

            switch await prepare(candidate: candidate, source: source, now: timestamp) {
            case .blocked(let reason):
                guard enabled, generation == requestedGeneration else { break }
                checks[candidate.id] = .blocked(reason)
                nextChecks[candidate.id] = timestamp.addingTimeInterval(60)
            case .waiting(let date):
                guard enabled, generation == requestedGeneration else { break }
                checks[candidate.id] = .waiting(date)
                nextChecks[candidate.id] = date ?? timestamp.addingTimeInterval(60)
            case .ready(let prepared):
                guard enabled, generation == requestedGeneration, !storageFailed, !Task.isCancelled else { return }
                await sendAutomatically(candidate: candidate, prepared: prepared, generation: requestedGeneration)
            }
        }
    }

    private func sendAutomatically(
        candidate: AntigravityResumeCandidate,
        prepared: Prepared,
        generation expectedGeneration: UInt64
    ) async {
        var next = checkpoint
        guard next.queue.beginLocalAttempt(id: candidate.id), persist(next) else { return }
        isSending = true
        defer { isSending = false }

        let outcome = await sender.send(
            executable: prepared.executable,
            target: prepared.target,
            workspaceURL: prepared.workspaceURL,
            home: home,
            store: attemptStore,
            authorize: { [self] in
                let checkNow = nowProvider()
                guard enabled, generation == expectedGeneration, !storageFailed, !Task.isCancelled else {
                    throw CancellationError()
                }
                guard (0...60).contains(checkNow.timeIntervalSince(prepared.quota.observedAt)),
                      (0...15).contains(checkNow.timeIntervalSince(prepared.checkedAt)) else {
                    throw CancellationError()
                }
                let latestSummary = try readSummary(home, candidate.conversationID)
                let latestSession = AntigravityResumeSessionEvidence(
                    conversationID: candidate.conversationID,
                    latestStepIndex: latestSummary.latestStepIndex,
                    isIdle: latestSummary.isIdle,
                    isArchived: latestSummary.isArchived,
                    isTopLevel: latestSummary.isTopLevel,
                    isUnlocked: isUnlocked(home, candidate.conversationID),
                    observedAt: checkNow
                )
                guard case .ready = AntigravityResumePolicy.evaluate(candidate, quota: prepared.quota, session: latestSession, now: checkNow) else {
                    throw CancellationError()
                }
                try prepared.target.revalidate(now: checkNow)
            },
            onSubmitted: { [self] in
                var updated = checkpoint
                updated.queue.recordSubmitted(id: candidate.id)
                _ = persist(updated)
            }
        )
        finishSend(candidateID: candidate.id, outcome: outcome)
        await refreshHistory()
    }

    func sendManually(candidate: AntigravityResumeCandidate) async {
        guard !isBusy, !storageFailed else { return }
        manualError = nil
        guard let source = sourceForCandidate(candidate) else {
            manualError = AntigravityResumeBlockReason.sourceUnavailable.message
            return
        }
        let now = nowProvider()
        let target: AntigravityCLIQueueTarget
        do {
            target = try AntigravityCLIQueueTarget.read(transcriptURL: source, conversationID: candidate.conversationID, now: now)
            guard target.failedStepIndex == candidate.failedStepIndex else {
                manualError = AntigravityResumeBlockReason.sessionChanged.message
                return
            }
        } catch {
            manualError = AntigravityResumeBlockReason.sessionChanged.message
            return
        }

        let summary = try? readSummary(home, candidate.conversationID)
        guard let workspacePath = summary?.workspacePath ?? candidate.workspacePath,
              !workspacePath.isEmpty else {
            manualError = AntigravityResumeBlockReason.workspaceUnavailable.message
            return
        }
        let executable: URL
        do {
            executable = try await resolveExecutable()
        } catch let failure as MacAntigravityFailure {
            manualError = blockReason(for: failure).message
            return
        } catch {
            manualError = AntigravityResumeBlockReason.cliUnavailable.message
            return
        }

        var next = checkpoint
        guard next.queue.beginManualAttempt(id: candidate.id) else {
            manualError = AntigravityResumeBlockReason.previousAttempt.message
            return
        }
        guard persist(next) else { return }

        isSending = true
        defer { isSending = false }
        let outcome = await sender.send(
            executable: executable,
            target: target,
            workspaceURL: URL(fileURLWithPath: workspacePath, isDirectory: true),
            home: home,
            store: attemptStore,
            onSubmitted: { [self] in
                var updated = checkpoint
                updated.queue.recordSubmitted(id: candidate.id)
                _ = persist(updated)
            }
        )
        if outcome != .observed {
            manualError = sender.message
        }
        finishSend(candidateID: candidate.id, outcome: outcome)
        await refreshHistory()
    }

    private func finishSend(candidateID: String, outcome: AntigravityCLIResumeController.Outcome) {
        var next = checkpoint
        switch outcome {
        case .observed:
            next.queue.recordObserved(id: candidateID)
        case .uncertain:
            next.queue.recordUncertain(id: candidateID)
        case .notSent:
            next.queue.recordNotSent(id: candidateID)
        case .deferred:
            next.queue.deferUnsentAttempt(id: candidateID)
        }
        guard persist(next) else { return }
        checks[candidateID] = nil
        nextChecks[candidateID] = nil
        if outcome == .deferred {
            nextChecks[candidateID] = nowProvider().addingTimeInterval(60)
        } else if outcome == .observed {
            enqueue(candidateID, kind: "observed", now: nowProvider())
        }
    }

    func refreshHistory() async {
        let store = attemptStore
        let result = await Task.detached(priority: .utility) { store.recent() }.value
        recentAttempts = result.records
        historyWarning = result.unreadable || result.truncated
    }

    private func blockReason(for failure: MacAntigravityFailure) -> AntigravityResumeBlockReason {
        switch failure {
        case .missingCLI, .unsupportedCLI: return .cliUnavailable
        case .signInRequired: return .signInRequired
        case .slashCommandsDisabled, .unverifiedSettings: return .settingsBlocked
        case .timedOut, .commandFailed, .invalidReport: return .quotaUnknown
        }
    }

    private func enqueue(_ candidateID: String, kind: String, now: Date) {
        guard !storageFailed else { return }
        var next = checkpoint
        var ledger = next.notifications ?? AntigravityResumeNotificationLedger()
        ledger.enqueue(candidateID: candidateID, kind: kind, now: now)
        next.notifications = ledger
        _ = persist(next)
    }

    private func flushNotifications() async {
        guard notificationsEnabled, !storageFailed, !flushingNotifications else { return }
        flushingNotifications = true
        defer { flushingNotifications = false }
        for (kind, events) in (checkpoint.notifications ?? .init()).due(at: nowProvider()) {
            do {
                try await notifications.deliver(kind: kind, events: events)
            } catch {
                continue
            }
            notificationPermissionDenied = notifications.permissionDenied
            var next = checkpoint
            next.notifications?.markDelivered(events)
            guard persist(next) else { return }
        }
    }

    @discardableResult
    private func persist(_ next: AntigravityMonitorCheckpoint) -> Bool {
        do {
            if requiresSave || checkpoint != next || !FileManager.default.fileExists(atPath: store.url.path) {
                try store.save(next)
            }
            checkpoint = next
            requiresSave = false
            candidates = next.queue.candidates
            return true
        } catch {
            storageFailed = true
            return false
        }
    }
}
