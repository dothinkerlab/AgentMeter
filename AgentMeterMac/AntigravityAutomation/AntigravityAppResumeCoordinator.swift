import Foundation
import Combine
import Darwin
import AgentMeterCore

struct AntigravityAppMonitorCheckpoint: Codable, Equatable, Sendable {
    var version = 1
    var monitoringSince: Date
    var candidates: [AntigravityAppResumeCandidate] = []
    var consumedEventIDs: Set<String> = []
}

struct AntigravityAppMonitorCheckpointStore: Sendable {
    let url: URL
    enum StoreError: Error { case invalid, writeFailed }

    static var standard: Self {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentMeter/AntigravityAppAutomation/checkpoint.json")
        return Self(url: url)
    }

    func load() throws -> AntigravityAppMonitorCheckpoint? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 4 * 1024 * 1024 else {
            throw StoreError.invalid
        }
        let checkpoint = try JSONDecoder().decode(AntigravityAppMonitorCheckpoint.self, from: Data(contentsOf: url))
        guard checkpoint.version == 1,
              checkpoint.candidates.count <= 500,
              checkpoint.monitoringSince.timeIntervalSince1970.isFinite else {
            throw StoreError.invalid
        }
        return checkpoint
    }

    func save(_ checkpoint: AntigravityAppMonitorCheckpoint) throws {
        let data = try JSONEncoder().encode(checkpoint)
        guard data.count <= 4 * 1024 * 1024 else { throw StoreError.invalid }
        let manager = FileManager.default
        let dir = url.deletingLastPathComponent()
        try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.writeFailed
        }
        defer { try? manager.removeItem(at: temp) }
        let handle = try FileHandle(forWritingTo: temp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(temp.path, url.path) == 0 else {
            throw StoreError.writeFailed
        }
    }
}

@MainActor
final class AntigravityAppResumeCoordinator: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var bridgeStatus: AntigravityBridgeInstallStatus = .notInstalled
    @Published private(set) var lastStopDebug: AntigravityBridgeStopDebug?
    @Published private(set) var candidates: [AntigravityAppResumeCandidate] = []
    @Published private(set) var checks: [String: AntigravityAppResumeCheck] = [:]
    @Published private(set) var nextChecks: [String: Date] = [:]
    @Published private(set) var isScanning = false
    @Published private(set) var isSending = false
    @Published private(set) var storageFailed = false
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var bridgeMessage: String?
    @Published private(set) var testResultMessage: String?
    @Published private(set) var isTesting = false
    @Published private(set) var recentAttempts: [AntigravityAppResumeAttemptStore.Summary] = []

    let sender: AntigravityAppBridgeSender
    let installer: AntigravityAppBridgeInstaller
    let paths: AntigravityAppBridgePaths

    static let enabledKey = "antigravityAppAutomaticResumeEnabled"
    private static let introductionKey = "antigravityAppResumeIntroductionSeen"

    private let defaults: UserDefaults
    private let store: AntigravityAppMonitorCheckpointStore
    private let attemptStore: AntigravityAppResumeAttemptStore
    private let fetchQuota: @Sendable () async throws -> MacAntigravityQuota
    private let nowProvider: () -> Date

    private var checkpoint: AntigravityAppMonitorCheckpoint
    private var generation: UInt64 = 0
    private var requiresSave = false
    private var timer: Task<Void, Never>?
    private var senderChanges: AnyCancellable?

    var isBusy: Bool { isScanning || isSending }
    var pending: [AntigravityAppResumeCandidate] {
        candidates.filter { $0.state == .pending }.sorted { $0.detectedAt < $1.detectedAt }
    }
    var hasSeenIntroduction: Bool { defaults.bool(forKey: Self.introductionKey) }
    var isBridgeInstalled: Bool {
        if case .notInstalled = bridgeStatus { return false }
        return true
    }

    init(
        defaults: UserDefaults = .standard,
        paths: AntigravityAppBridgePaths = .standard,
        storeURL: URL? = nil,
        attemptsDirectory: URL? = nil,
        now: @escaping () -> Date = Date.init,
        fetchQuota: @escaping @Sendable () async throws -> MacAntigravityQuota = { try await MacAntigravityCLI().fetch() },
        receiptTimeout: TimeInterval = 15,
        observationDuration: TimeInterval = 60,
        pollInterval: TimeInterval = 0.25
    ) {
        self.defaults = defaults
        self.paths = paths
        self.installer = AntigravityAppBridgeInstaller(paths: paths)
        self.store = storeURL.map { AntigravityAppMonitorCheckpointStore(url: $0) } ?? .standard
        self.attemptStore = attemptsDirectory.map { AntigravityAppResumeAttemptStore(directory: $0) } ?? .standard
        self.nowProvider = now
        self.fetchQuota = fetchQuota
        self.sender = AntigravityAppBridgeSender(
            paths: paths,
            receiptTimeout: receiptTimeout,
            observationDuration: observationDuration,
            pollInterval: pollInterval
        )
        self.enabled = defaults.bool(forKey: Self.enabledKey)
        self.checkpoint = AntigravityAppMonitorCheckpoint(monitoringSince: now())

        do {
            if var saved = try self.store.load() {
                var modified = false
                for index in saved.candidates.indices
                where [.attempting, .submitted].contains(saved.candidates[index].state) {
                    saved.candidates[index].state = .uncertain
                    modified = true
                }
                requiresSave = modified
                checkpoint = saved
                candidates = saved.candidates
            }
        } catch {
            storageFailed = true
            enabled = false
            defaults.set(false, forKey: Self.enabledKey)
        }
        senderChanges = sender.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        refreshBridgeStatus()
    }

    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    deinit {
        timer?.cancel()
    }

    private func tick() async {
        let now = nowProvider()
        if requiresSave {
            guard persist(checkpoint) else { return }
        }
        refreshBridgeStatus(now: now)
        if enabled, !isBusy, lastCheckedAt.map({ now.timeIntervalSince($0) >= 60 }) ?? true {
            await poll(now: now)
        } else if enabled, !isBusy, nextChecks.values.contains(where: { $0 <= now }) {
            await checkPending(now: now)
        }
    }

    func refreshBridgeStatus(now: Date? = nil) {
        let timestamp = now ?? nowProvider()
        bridgeStatus = installer.status(now: timestamp)
        lastStopDebug = installer.readStopDebug()
    }

    func installBridge() {
        do {
            try installer.install()
            bridgeMessage = L10n.string("伴生插件已写入 ~/.gemini/config/plugins/agentmeter-antigravity-bridge。只需在 Antigravity 插件页启用 AgentMeter Bridge 插件即可自动拉起后台 Sidecar（无需在 Automations 中单独启用）。")
            refreshBridgeStatus()
        } catch {
            bridgeMessage = L10n.format("安装伴生插件失败：%@", error.localizedDescription)
        }
    }

    func uninstallBridge() {
        do {
            try installer.uninstall()
            if enabled {
                setEnabled(false)
            }
            bridgeMessage = L10n.string("已移除伴生插件目录。")
            refreshBridgeStatus()
        } catch {
            bridgeMessage = L10n.format("卸载伴生插件失败：%@", error.localizedDescription)
        }
    }

    func setEnabled(_ value: Bool, now: Date? = nil) {
        guard value != enabled, !(value && storageFailed) else { return }
        let timestamp = now ?? nowProvider()
        generation &+= 1
        var next = checkpoint
        if value {
            next.monitoringSince = timestamp
        }
        guard persist(next) else { return }
        enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        checks = [:]
        nextChecks = [:]
        lastCheckedAt = nil
        if value {
            defaults.set(true, forKey: Self.introductionKey)
            Task { [weak self] in await self?.poll() }
        }
    }

    func cancel(id: String) {
        guard !isSending else { return }
        generation &+= 1
        var next = checkpoint
        if let index = next.candidates.firstIndex(where: { $0.id == id && $0.state == .pending }) {
            next.candidates[index].state = .cancelled
        }
        if persist(next) {
            checks[id] = nil
            nextChecks[id] = nil
        }
    }

    func recheck() async {
        nextChecks = [:]
        refreshBridgeStatus()
        await poll()
    }

    func poll(now: Date? = nil) async {
        let timestamp = now ?? nowProvider()
        refreshBridgeStatus(now: timestamp)
        guard enabled, !storageFailed, !isBusy else { return }
        isScanning = true

        var next = checkpoint
        var consumedFiles: [URL] = []

        if let files = try? FileManager.default.contentsOfDirectory(
            at: paths.inboxDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true,
                      let data = try? Data(contentsOf: url),
                      let event = try? JSONDecoder().decode(AntigravityAppInboxEvent.self, from: data) else {
                    continue
                }
                consumedFiles.append(url)
                guard event.surface == "app",
                      event.quotaExhausted,
                      event.terminationReason == "ERROR",
                      UUID(uuidString: event.conversationID) != nil,
                      event.stoppedAt >= next.monitoringSince.timeIntervalSince1970,
                      !next.consumedEventIDs.contains(event.eventID) else {
                    continue
                }
                next.consumedEventIDs.insert(event.eventID)
                let projectName = (event.workspacePaths?.first ?? event.cwd).flatMap { raw -> String? in
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    return String(URL(fileURLWithPath: trimmed).lastPathComponent.prefix(128))
                }
                let candidate = AntigravityAppResumeCandidate(
                    conversationID: event.conversationID,
                    eventID: event.eventID,
                    detectedAt: Date(timeIntervalSince1970: event.stoppedAt),
                    projectName: projectName,
                    modelName: event.modelName,
                    transcriptPath: event.transcriptPath,
                    transcriptSize: event.transcriptSize,
                    transcriptFileID: event.transcriptFileID,
                    transcriptTailSHA256: event.transcriptTailSHA256
                )
                if !next.candidates.contains(where: { $0.id == candidate.id }), next.candidates.count < 500 {
                    for index in next.candidates.indices
                    where next.candidates[index].conversationID == candidate.conversationID
                        && [.pending, .uncertain].contains(next.candidates[index].state) {
                        next.candidates[index].state = .superseded
                    }
                    next.candidates.append(candidate)
                }
            }
        }

        // Invalidate pending candidates whose transcript fingerprint already moved.
        for index in next.candidates.indices where next.candidates[index].state == .pending {
            let item = next.candidates[index]
            if let path = item.transcriptPath,
               !AntigravityAppTranscriptFingerprint.verify(
                   path: path,
                   size: item.transcriptSize,
                   fileID: item.transcriptFileID,
                   tailSHA256: item.transcriptTailSHA256,
                   allowedRoot: paths.appDataDirectory
               ) {
                next.candidates[index].state = .superseded
            }
        }

        let persisted = persist(next)
        isScanning = false
        guard persisted else { return }
        for url in consumedFiles {
            try? FileManager.default.removeItem(at: url)
        }
        lastCheckedAt = timestamp
        let liveIDs = Set(pending.map(\.id))
        checks = checks.filter { liveIDs.contains($0.key) }
        nextChecks = nextChecks.filter { liveIDs.contains($0.key) }
        await checkPending(now: timestamp)
    }

    func checkPending(now: Date? = nil) async {
        let timestamp = now ?? nowProvider()
        guard enabled, !storageFailed, !isBusy else { return }
        refreshBridgeStatus(now: timestamp)
        isScanning = true
        defer { isScanning = false }
        let expectedGeneration = generation

        for candidate in pending {
            guard enabled, generation == expectedGeneration, !storageFailed, !Task.isCancelled else { break }
            if let nextDate = nextChecks[candidate.id], nextDate > timestamp { continue }
            checks[candidate.id] = .checking

            guard case .connected = bridgeStatus else {
                let reason: AntigravityAppResumeBlockReason
                switch bridgeStatus {
                case .notInstalled: reason = .bridgeNotInstalled
                case .waitingForEnable, .degraded: reason = .bridgeUnavailable
                case .needsUpdate: reason = .bridgeDegraded
                case .connected: reason = .bridgeUnavailable
                }
                checks[candidate.id] = .blocked(reason)
                nextChecks[candidate.id] = timestamp.addingTimeInterval(60)
                continue
            }

            guard AntigravityAppTranscriptFingerprint.verify(
                path: candidate.transcriptPath,
                size: candidate.transcriptSize,
                fileID: candidate.transcriptFileID,
                tailSHA256: candidate.transcriptTailSHA256,
                allowedRoot: paths.appDataDirectory
            ) else {
                checks[candidate.id] = .blocked(.sessionChanged)
                nextChecks[candidate.id] = timestamp.addingTimeInterval(60)
                continue
            }

            let fetchedQuota: MacAntigravityQuota
            do {
                fetchedQuota = try await fetchQuota()
            } catch let failure as MacAntigravityFailure {
                checks[candidate.id] = .blocked(mapFailure(failure))
                nextChecks[candidate.id] = timestamp.addingTimeInterval(60)
                continue
            } catch {
                checks[candidate.id] = .blocked(.quotaUnknown)
                nextChecks[candidate.id] = timestamp.addingTimeInterval(60)
                continue
            }

            let evalNow = nowProvider()
            let coreCandidate = AntigravityResumeCandidate(
                conversationID: candidate.conversationID,
                failedStepIndex: 0,
                detectedAt: candidate.detectedAt,
                projectName: candidate.projectName,
                workspacePath: nil,
                modelName: candidate.modelName
            )
            let session = AntigravityResumeSessionEvidence(
                conversationID: candidate.conversationID,
                latestStepIndex: 0,
                isIdle: true,
                isArchived: false,
                isTopLevel: true,
                isUnlocked: true,
                observedAt: evalNow
            )

            switch AntigravityResumePolicy.evaluate(coreCandidate, quota: fetchedQuota.resumeQuota, session: session, now: evalNow) {
            case .blocked(let reason):
                checks[candidate.id] = .blocked(mapCoreBlock(reason))
                nextChecks[candidate.id] = evalNow.addingTimeInterval(60)
            case .waiting(let date):
                checks[candidate.id] = .waiting(date)
                nextChecks[candidate.id] = date ?? evalNow.addingTimeInterval(60)
            case .ready:
                await dispatchAutomatically(candidate: candidate, expectedGeneration: expectedGeneration)
            }
        }
    }

    private func dispatchAutomatically(candidate: AntigravityAppResumeCandidate, expectedGeneration: UInt64) async {
        var next = checkpoint
        guard let index = next.candidates.firstIndex(where: { $0.id == candidate.id && $0.state == .pending }),
              !next.candidates.contains(where: { [.attempting, .submitted].contains($0.state) }) else {
            return
        }
        next.candidates[index].state = .attempting
        guard persist(next) else { return }
        isSending = true
        defer { isSending = false }

        let outcome = await sender.send(
            candidate: candidate,
            store: attemptStore,
            now: nowProvider,
            authorize: { [self] in
                guard enabled, generation == expectedGeneration, !storageFailed, !Task.isCancelled else {
                    throw CancellationError()
                }
                refreshBridgeStatus(now: nowProvider())
                guard case .connected = bridgeStatus else {
                    throw CancellationError()
                }
            },
            onSubmitted: { [self] in
                var updated = checkpoint
                if let idx = updated.candidates.firstIndex(where: { $0.id == candidate.id && $0.state == .attempting }) {
                    updated.candidates[idx].state = .submitted
                    _ = persist(updated)
                }
            }
        )
        finishSend(candidateID: candidate.id, outcome: outcome)
        await refreshHistory()
    }

    func sendManually(candidate: AntigravityAppResumeCandidate) async {
        guard !isBusy, !storageFailed else { return }
        var next = checkpoint
        guard let index = next.candidates.firstIndex(where: { $0.id == candidate.id && $0.state == .pending }) else {
            return
        }
        next.candidates[index].state = .attempting
        guard persist(next) else { return }
        isSending = true
        defer { isSending = false }

        let outcome = await sender.send(
            candidate: candidate,
            store: attemptStore,
            now: nowProvider,
            onSubmitted: { [self] in
                var updated = checkpoint
                if let idx = updated.candidates.firstIndex(where: { $0.id == candidate.id && $0.state == .attempting }) {
                    updated.candidates[idx].state = .submitted
                    _ = persist(updated)
                }
            }
        )
        finishSend(candidateID: candidate.id, outcome: outcome)
        await refreshHistory()
    }

    func runBridgeTest(conversationID: String, prompt: String) async {
        let trimmedID = conversationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: trimmedID) != nil else {
            testResultMessage = L10n.string("请输入有效的桌面版会话 UUID。")
            return
        }
        refreshBridgeStatus()
        guard case .connected = bridgeStatus else {
            testResultMessage = L10n.string("伴生 Sidecar 尚未连接，请先安装；只需在 Antigravity 插件页启用 AgentMeter Bridge 插件即可自动拉起后台 Sidecar（无需在 Automations 中单独启用）。")
            return
        }
        isTesting = true
        defer { isTesting = false }
        if let receipt = await sender.sendDiagnosticTest(conversationID: trimmedID, prompt: prompt, now: nowProvider) {
            let detail = receipt.detail ?? receipt.reason ?? ""
            testResultMessage = L10n.format("回执：%@ %@", receipt.status, detail)
        } else {
            testResultMessage = L10n.string("等待 Sidecar 测试回执超时。")
        }
    }

    private func finishSend(candidateID: String, outcome: AntigravityAppBridgeSender.Outcome) {
        var next = checkpoint
        guard let index = next.candidates.firstIndex(where: { $0.id == candidateID }) else { return }
        switch outcome {
        case .observed:
            next.candidates[index].state = .observed
            checks[candidateID] = nil
            nextChecks[candidateID] = nil
        case .blocked(let reason):
            if reason == .previousAttempt {
                next.candidates[index].state = .uncertain
                checks[candidateID] = nil
                nextChecks[candidateID] = nil
            } else {
                next.candidates[index].state = .pending
                checks[candidateID] = .blocked(reason)
                nextChecks[candidateID] = nowProvider().addingTimeInterval(60)
            }
        case .uncertain:
            next.candidates[index].state = .uncertain
            checks[candidateID] = nil
            nextChecks[candidateID] = nil
        case .deferred:
            next.candidates[index].state = .pending
            nextChecks[candidateID] = nowProvider().addingTimeInterval(60)
        }
        _ = persist(next)
    }

    func refreshHistory() async {
        let store = attemptStore
        recentAttempts = await Task.detached(priority: .utility) { store.recent().records }.value
    }

    private func mapFailure(_ failure: MacAntigravityFailure) -> AntigravityAppResumeBlockReason {
        switch failure {
        case .missingCLI, .unsupportedCLI: return .cliUnavailable
        case .signInRequired: return .signInRequired
        case .slashCommandsDisabled, .unverifiedSettings: return .settingsBlocked
        case .timedOut, .commandFailed, .invalidReport: return .quotaUnknown
        }
    }

    private func mapCoreBlock(_ reason: AntigravityResumeBlockReason) -> AntigravityAppResumeBlockReason {
        switch reason {
        case .modelGroupUnknown: return .modelGroupUnknown
        case .sessionArchived: return .sessionArchived
        case .sessionActive: return .sessionActive
        case .sessionChanged: return .sessionChanged
        case .sourceUnavailable: return .sourceUnavailable
        case .previousAttempt: return .previousAttempt
        case .cliUnavailable: return .cliUnavailable
        case .signInRequired: return .signInRequired
        case .settingsBlocked: return .settingsBlocked
        default: return .quotaUnknown
        }
    }

    @discardableResult
    private func persist(_ next: AntigravityAppMonitorCheckpoint) -> Bool {
        do {
            if requiresSave || checkpoint != next || !FileManager.default.fileExists(atPath: store.url.path) {
                try store.save(next)
            }
            checkpoint = next
            requiresSave = false
            candidates = next.candidates
            return true
        } catch {
            storageFailed = true
            return false
        }
    }
}
