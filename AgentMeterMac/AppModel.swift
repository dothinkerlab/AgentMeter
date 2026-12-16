import Foundation
import Combine
import AppKit
import ServiceManagement
import SweetCookieKit
import AgentMeterCore

struct MacGeminiProfile: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
}

struct MacGeminiChromeImporter: Sendable {
    func profiles() -> [MacGeminiProfile] {
        let client = BrowserCookieClient()
        let profiles = client.stores(for: .chrome).map(\.profile)
        var seen = Set<String>()
        return profiles.filter { seen.insert($0.id).inserted }
            .map { MacGeminiProfile(id: $0.id, name: $0.name) }
            .sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
    }

    static func defaultProfile(_ profiles: [MacGeminiProfile]) -> MacGeminiProfile? {
        profiles.first(where: { $0.name == "Default" })
            ?? profiles.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }.first
    }

    func cookies(profileID: String, allowInteraction: Bool) throws -> String {
        let read: () throws -> String = {
            let client = BrowserCookieClient()
            let stores = client.stores(for: .chrome)
                .filter { $0.profile.id == profileID }
                .sorted { $0.kind == .network && $1.kind != .network }
            guard !stores.isEmpty else { throw GeminiWebAdapter.FetchError.missingCookie }
            let query = BrowserCookieQuery(
                domains: ["gemini.google.com", "google.com"],
                domainMatch: .exact,
                includeExpired: false
            )
            for store in stores {
                let records = try client.records(matching: query, in: store)
                let rawHeader = Self.header(records, path: GeminiWebAdapter.queryPath)
                if !rawHeader.isEmpty {
                    return try GeminiWebCookieHeader.normalize(rawHeader)
                }
            }
            throw GeminiWebAdapter.FetchError.missingCookie
        }
        do {
            return try MacBrowserCookieAccess.read(allowInteraction: allowInteraction, read)
        } catch let failure as GeminiWebAdapter.FetchError {
            throw failure
        } catch let error as BrowserCookieError {
            switch error {
            case .accessDenied: throw GeminiWebAdapter.FetchError.accessDenied
            case .notFound: throw GeminiWebAdapter.FetchError.missingCookie
            case .loadFailed: throw GeminiWebAdapter.FetchError.transport
            }
        } catch {
            throw GeminiWebAdapter.FetchError.accessDenied
        }
    }

    static func header(_ records: [BrowserCookieRecord], path: String, now: Date = Date()) -> String {
        records.enumerated().filter { _, record in
            let domain = record.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let matchesDomain = record.scope == .hostOnly
                ? domain == "gemini.google.com"
                : (domain == "gemini.google.com" || domain == "google.com")
            let matchesPath = record.path == path || (path.hasPrefix(record.path)
                && (record.path.hasSuffix("/") || path.dropFirst(record.path.count).first == "/"))
            return matchesDomain && matchesPath && (record.expires == nil || record.expires! > now)
                && !record.name.isEmpty && !record.value.isEmpty
        }.sorted { lhs, rhs in
            if lhs.element.path.count != rhs.element.path.count {
                return lhs.element.path.count > rhs.element.path.count
            }
            let lhsDomain = lhs.element.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let rhsDomain = rhs.element.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if lhsDomain != rhsDomain {
                return lhsDomain == "gemini.google.com"
            }
            return lhs.offset < rhs.offset
        }.map { "\($0.element.name)=\($0.element.value)" }.joined(separator: "; ")
    }
}

struct DeviceCodingCollectedValue: Sendable {
    let snapshot: QuotaSnapshot
    let cloudSync: DeviceCodingCloudSyncState
}

enum DeviceCodingProviderCollectionResult: Sendable {
    case collected(DeviceCodingCollectedValue, generation: UInt64)
    case unavailable(ToolKind, generation: UInt64)
    case superseded(ToolKind, generation: UInt64)

    var tool: ToolKind {
        switch self {
        case .collected(let value, _): value.snapshot.tool
        case .unavailable(let tool, _), .superseded(let tool, _): tool
        }
    }

    var generation: UInt64 {
        switch self {
        case .collected(_, let generation),
             .unavailable(_, let generation),
             .superseded(_, let generation):
            generation
        }
    }
}

struct DeviceCodingCollectionBatch: Sendable {
    let results: [DeviceCodingProviderCollectionResult]
}

struct DeviceCodingCollectionState: Sendable {
    let snapshots: [QuotaSnapshot]
    let cloudSyncPendingTools: Set<ToolKind>

    static func merging(
        currentSnapshots: [QuotaSnapshot],
        currentPendingTools: Set<ToolKind>,
        batch: DeviceCodingCollectionBatch,
        activeTools: Set<ToolKind>,
        latestGenerations: [ToolKind: UInt64]
    ) -> Self {
        var snapshotsByTool: [ToolKind: QuotaSnapshot] = [:]
        for snapshot in currentSnapshots where activeTools.contains(snapshot.tool) {
            snapshotsByTool[snapshot.tool] = snapshot
        }
        var pendingTools = currentPendingTools.intersection(activeTools)

        for result in batch.results {
            guard activeTools.contains(result.tool) else { continue }
            guard latestGenerations[result.tool] == result.generation else {
                // A later request owns this provider, even when this batch
                // finished fetching it before the later request began.
                continue
            }
            switch result {
            case .collected(let value, _):
                snapshotsByTool[value.snapshot.tool] = value.snapshot
                if value.cloudSync == .pending {
                    pendingTools.insert(value.snapshot.tool)
                } else {
                    pendingTools.remove(value.snapshot.tool)
                }
            case .unavailable(let tool, _):
                snapshotsByTool.removeValue(forKey: tool)
                pendingTools.remove(tool)
            case .superseded:
                // A later per-provider request owns this tool. Preserve the
                // state it may already have published.
                break
            }
        }

        return Self(
            snapshots: MacCodingProviderPreferences.tools.compactMap { snapshotsByTool[$0] },
            cloudSyncPendingTools: pendingTools
        )
    }
}

/// 菜单栏 app 的运行时大脑:启动即采、每 2 分钟采(额度 < 10% 时 1 分钟)、唤醒补采;登录项开关;状态供 UI/菜单栏 label 用。
@MainActor
final class AppModel: ObservableObject {
    let appUpdater = MacAppUpdater()
    let arkPlanController: MacArkPlanController
    private var arkObservation: AnyCancellable?
    let perplexityController: MacPerplexityController
    var perplexityUsage: PerplexityUsage? { perplexityController.usage }
    private var perplexityObservation: AnyCancellable?
    let typeSafeController: MacTypeSafeController
    var typesafeUsage: TypeSafeUsage? { typeSafeController.usage }
    private var typeSafeObservation: AnyCancellable?
    let antigravityController: MacAntigravityController
    private var antigravityObservation: AnyCancellable?

    @Published private(set) var results: [QuotaCollector.Result] = []
    @Published private(set) var lastCollectedAt: Date?
    @Published private(set) var isCollecting = false
    @Published private(set) var loginItemEnabled = false
    /// DeepSeek 余额(旁路采集,不入 CloudKit/QuotaSnapshot 体系)。
    /// 缺 API key 时为 nil;取数失败时翻 stale(若有旧值)或 unknown(无旧值)。
    @Published private(set) var deepSeekBalance: DeepSeekBalance?
    /// OpenRouter 当前 key 用量(本地旁路,不入 CloudKit/Watch)。
    @Published private(set) var openRouterUsage: OpenRouterUsage?
    /// xAI API 团队账单(本地旁路,不入 CloudKit/Watch)。
    @Published private(set) var grokAPIUsage: GrokAPIUsage?
    @Published private(set) var kimiAPIBalance: KimiAPIBalance?
    @Published private(set) var openAIAPIUsage: APICostUsage?
    @Published private(set) var anthropicAPIUsage: APICostUsage?
    @Published private(set) var cursorTeamUsage: CursorTeamUsage?
    @Published private(set) var miniMaxStatus = MacPlanQueryStatus()
    @Published private(set) var deviceCodingSnapshots: [QuotaSnapshot] = []
    @Published private(set) var extendedResults: [QuotaCollector.Result] = []
    @Published private(set) var deviceCodingCloudSyncPendingTools: Set<ToolKind> = []
    @Published private(set) var geminiUsageSource: GeminiUsageSource
    @Published private(set) var geminiWebCookieSource: GeminiWebCookieSource
    @Published private(set) var geminiChromeProfileID: String
    @Published private(set) var geminiChromeProfiles: [MacGeminiProfile] = []
    @Published private(set) var geminiHasManualCookie = false
    @Published private(set) var geminiChecking = false
    @Published private(set) var geminiErrorMessage: String?
    @Published private(set) var displayOrder: [MacDisplayItemID]
    @Published private(set) var hiddenDisplayItems: Set<MacDisplayItemID>
    @Published var toolDisplayOrder: String {
        didSet { defaults.set(toolDisplayOrder, forKey: Self.toolDisplayOrderKey) }
    }
    @Published var showsStatusPercentage: Bool {
        didSet { defaults.set(showsStatusPercentage, forKey: Self.showsStatusPercentageKey) }
    }
    @Published var hidesInactiveTools: Bool {
        didSet { defaults.set(hidesInactiveTools, forKey: Self.hidesInactiveToolsKey) }
    }
    @Published var showsChatGPTOnMain: Bool {
        didSet {
            MainToolVisibilityPreferences.setVisible(
                showsChatGPTOnMain, for: .codex, defaults: defaults
            )
        }
    }
    @Published var showsClaudeOnMain: Bool {
        didSet {
            MainToolVisibilityPreferences.setVisible(
                showsClaudeOnMain, for: .claudeCode, defaults: defaults
            )
        }
    }
    @Published var fiveHourResetNotificationsEnabled: Bool {
        didSet {
            defaults.set(fiveHourResetNotificationsEnabled, forKey: Self.fiveHourResetNotificationsKey)
            Task { await handleFiveHourResetNotificationSettingChange(fiveHourResetNotificationsEnabled) }
        }
    }

    static let defaultInterval: TimeInterval = 2 * 60
    static let lowQuotaInterval: TimeInterval = 1 * 60
    static let lowQuotaThreshold: Double = 10
    static let staleThreshold: TimeInterval = 15 * 60
    static let cursorTeamInterval: TimeInterval = 10 * 60
    static let legacyTools: [ToolKind] = AgentToolSelection.defaultTools
    static let tools: [ToolKind] = legacyTools + MacCodingProviderPreferences.tools + MacExtendedProviderPreferences.tools + [.arkCoding, .arkAgent, .antigravity]
    private static let toolDisplayOrderKey = "toolDisplayOrder"
    private static let showsStatusPercentageKey = "macShowsStatusPercentage"
    private static let hidesInactiveToolsKey = "hideInactiveTools"
    private static let fiveHourResetNotificationsKey = "fiveHourResetNotificationsEnabled"

    private let collector: QuotaCollector
    let codexResumeCoordinator: CodexResumeCoordinator
    let antigravityResumeCoordinator: AntigravityResumeCoordinator
    private var antigravityResumeObservation: AnyCancellable?
    let antigravityAppResumeCoordinator: AntigravityAppResumeCoordinator
    private var antigravityAppResumeObservation: AnyCancellable?
    private let defaults: UserDefaults
    private let resetNotificationScheduler: FiveHourResetNotificationScheduling
    private let cloudKitDeletionCoordinator: MacPendingCloudKitDeletionCoordinator
    private var loopTask: Task<Void, Never>?
    private var started = false
    private var deepSeekRequestGate = DeepSeekRequestGate()
    private var openRouterRequestGate = OpenRouterRequestGate()
    private var grokRequestGate = GrokRequestGate()
    private var kimiAPIRequestGate = KimiAPIRequestGate()
    private var openAIAPIRequestGate = APICostRequestGate()
    private var anthropicAPIRequestGate = APICostRequestGate()
    private var cursorTeamRequestGate = CursorTeamRequestGate()
    private var cursorTeamLastAttemptAt: Date?
    private var deviceCodingRequestGate = DeviceCodingRequestGate()
    private var deviceCodingPublishGenerations: [ToolKind: UInt64] = [:]
    private var extendedRequestGenerations: [ToolKind: UInt64] = [:]
    private var extendedRemoteLastAttempt: [ToolKind: Date] = [:]

    init(
        defaults: UserDefaults = .standard,
        resetNotificationScheduler: FiveHourResetNotificationScheduling = FiveHourResetNotificationScheduler(),
        antigravityController: MacAntigravityController? = nil,
        antigravityResumeCoordinator: AntigravityResumeCoordinator? = nil,
        antigravityAppResumeCoordinator: AntigravityAppResumeCoordinator? = nil
    ) {
        self.defaults = defaults
        self.geminiUsageSource = GeminiPreferences.usageSource(defaults: defaults)
        self.geminiWebCookieSource = GeminiPreferences.cookieSource(defaults: defaults)
        self.geminiChromeProfileID = defaults.string(forKey: GeminiPreferences.profileKey) ?? ""
        self.perplexityController = MacPerplexityController(defaults: defaults)
        self.typeSafeController = MacTypeSafeController(defaults: defaults)
        self.antigravityController = antigravityController ?? MacAntigravityController(
            defaults: defaults, cloudSync: MacAntigravityCloudSync(defaults: defaults)
        )
        self.arkPlanController = MacArkPlanController(defaults: defaults)
        self.codexResumeCoordinator = CodexResumeCoordinator(defaults: defaults)
        self.antigravityResumeCoordinator = antigravityResumeCoordinator ?? AntigravityResumeCoordinator(defaults: defaults)
        self.antigravityAppResumeCoordinator = antigravityAppResumeCoordinator ?? AntigravityAppResumeCoordinator(defaults: defaults)
        self.resetNotificationScheduler = resetNotificationScheduler
        self.cloudKitDeletionCoordinator = MacPendingCloudKitDeletionCoordinator(defaults: defaults)
        let legacyOrder = defaults.string(forKey: Self.toolDisplayOrderKey) ?? ""
        toolDisplayOrder = legacyOrder
        displayOrder = MacDisplayPreferences.order(defaults: defaults, legacyToolOrder: legacyOrder)
        var migratedHidden = MacDisplayPreferences.hidden(defaults: defaults)
        if defaults.object(forKey: MacDisplayPreferences.hiddenKey) == nil {
            if !MainToolVisibilityPreferences.isVisible(.codex, defaults: defaults) { migratedHidden.insert(.codex) }
            if !MainToolVisibilityPreferences.isVisible(.claudeCode, defaults: defaults) { migratedHidden.insert(.claudeCode) }
        }
        hiddenDisplayItems = migratedHidden
        showsStatusPercentage = defaults.object(forKey: Self.showsStatusPercentageKey) as? Bool ?? true
        hidesInactiveTools = defaults.object(forKey: Self.hidesInactiveToolsKey) as? Bool ?? true
        showsChatGPTOnMain = MainToolVisibilityPreferences.isVisible(.codex, defaults: defaults)
        showsClaudeOnMain = MainToolVisibilityPreferences.isVisible(.claudeCode, defaults: defaults)
        fiveHourResetNotificationsEnabled = defaults.object(forKey: Self.fiveHourResetNotificationsKey) as? Bool ?? false
        let fileLog = RotatingFileLog(
            fileURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/AgentMeter/agent.log"))
        collector = QuotaCollector(log: { message in
            let ts = ISO8601DateFormatter().string(from: Date())
            fileLog.append("[\(ts)] \(message)")
        })
        loginItemEnabled = (SMAppService.mainApp.status == .enabled)
        if let data = defaults.data(forKey: "miniMaxQueryStatus.v1") {
            do { self.miniMaxStatus = try JSONDecoder().decode(MacPlanQueryStatus.self, from: data) }
            catch { self.miniMaxStatus.issue = .storage }
        }
        arkObservation = arkPlanController.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        perplexityObservation = perplexityController.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        typeSafeObservation = typeSafeController.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        antigravityObservation = self.antigravityController.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        antigravityResumeObservation = self.antigravityResumeCoordinator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        antigravityAppResumeObservation = self.antigravityAppResumeCoordinator.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    /// 由 AppDelegate 在启动完成时调一次:订阅唤醒 + 开启定时采集循环。
    func start() {
        guard !started else { return }
        started = true
        codexResumeCoordinator.start()
        antigravityResumeCoordinator.start()
        antigravityAppResumeCoordinator.start()
        Task { [weak self] in
            await self?.resumePendingCloudKitDeletions()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task {
                await self?.codexResumeCoordinator.recheck()
                await self?.antigravityResumeCoordinator.recheck()
                await self?.antigravityAppResumeCoordinator.recheck()
                await self?.collectNow()
            }
        }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.collectNow()
                let interval = self?.nextCollectionInterval() ?? Self.defaultInterval
                // `try?` 是有意为之:取消时 sleep 抛 CancellationError 被吞掉,
                // 下一轮 `while` 读到 isCancelled==true 干净退出。别改成 `try`。
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
    }

    func collectNow(manualRefresh: Bool = false) async {
        async let namedRefresh: Void = ServiceAccounts.shared.refreshAll(manualRefresh ? .manual : .automatic)
        async let antigravity: Void = antigravityController.collect(force: manualRefresh)
        // Claude/Codex 正在采集时仍刷新 DeepSeek。设置页保存/删除 key 会触发这里,
        // 不能因全局采集锁而丢掉这次旁路刷新。
        if isCollecting {
            async let coding: Void = collectCurrentDeviceCodingProviders()
            async let deepSeek: Void = collectDeepSeek()
            async let openRouter: Void = collectOpenRouter()
            async let grok: Void = collectGrok()
            async let kimiAPI: Void = collectKimiAPI()
            async let openAIAPI: Void = collectOpenAIAPI()
            async let anthropicAPI: Void = collectAnthropicAPI()
            async let ark: Void = arkPlanController.collect()
            async let perplexity: Void = perplexityController.collect()
            async let typesafe: Void = typeSafeController.collect()
            async let cursorTeam: Void = collectCursorTeam()
            async let extended: Void = collectCurrentExtendedProviders(force: manualRefresh)
            _ = await (coding, deepSeek, openRouter, grok, kimiAPI, openAIAPI, anthropicAPI, ark, perplexity, typesafe, cursorTeam, extended, antigravity, namedRefresh)
            return
        }
        isCollecting = true
        async let codexMonitoring: Void = codexResumeCoordinator.poll()
        async let antigravityMonitoring: Void = antigravityResumeCoordinator.poll()
        async let antigravityAppMonitoring: Void = antigravityAppResumeCoordinator.poll()
        async let legacyResults = collector.collectAll(tools: Self.legacyTools)
        async let coding: Void = collectCurrentDeviceCodingProviders()
        // 本地旁路与 Claude/Codex、设备 Coding providers 互不依赖，首轮同时启动。
        async let deepSeek: Void = collectDeepSeek()
        async let openRouter: Void = collectOpenRouter()
        async let grok: Void = collectGrok()
        async let kimiAPI: Void = collectKimiAPI()
        async let openAIAPI: Void = collectOpenAIAPI()
        async let anthropicAPI: Void = collectAnthropicAPI()
        async let ark: Void = arkPlanController.collect()
        async let perplexity: Void = perplexityController.collect()
        async let typesafe: Void = typeSafeController.collect()
        async let cursorTeam: Void = collectCursorTeam()
        async let extended: Void = collectCurrentExtendedProviders(force: manualRefresh)
        results = await legacyResults
        await codexMonitoring
        await antigravityMonitoring
        await antigravityAppMonitoring
        _ = await (coding, deepSeek, openRouter, grok, kimiAPI, openAIAPI, anthropicAPI, ark, perplexity, typesafe, cursorTeam, extended, antigravity, namedRefresh)
        lastCollectedAt = Date()
        isCollecting = false
        if fiveHourResetNotificationsEnabled {
            await resetNotificationScheduler.scheduleResetAlerts(for: snapshots)
        }
    }

    /// 基于刚采集到的 snapshots 决定下一轮采集间隔:
    /// 剩余额度 < 10% 用 1 分钟,否则默认 2 分钟。
    /// 数据陈旧不提速(架构铁律 2/4:不可靠数据不参与调度决策)。
    private func nextCollectionInterval() -> TimeInterval {
        guard let s = preferredSnapshot,
              !isStale(s),
              let w = preferredStatusWindow(in: s) else {
            return Self.defaultInterval
        }
        return w.remainingPercent < Self.lowQuotaThreshold
            ? Self.lowQuotaInterval
            : Self.defaultInterval
    }

    /// DeepSeek 余额采集编排:读 Keychain API key → 调端点 → 失败时保留旧值翻 stale 或写 unknown。
    /// 与 Claude/Codex 路径相互独立(铁律 2 容错):DeepSeek 失败不影响其余工具展示。
    private func collectDeepSeek() async {
        let requestGeneration = deepSeekRequestGate.begin()
        let apiKey: String
        do {
            guard let key = try DeepSeekKeyStore.read(), !key.isEmpty else {
                guard deepSeekRequestGate.isCurrent(requestGeneration) else { return }
                deepSeekBalance = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.deepSeek, credentialExists: true) else {
                guard deepSeekRequestGate.isCurrent(requestGeneration) else { return }
                deepSeekBalance = nil
                return
            }
            apiKey = key
        } catch {
            guard deepSeekRequestGate.isCurrent(requestGeneration) else { return }
            deepSeekBalance = .degraded(
                from: deepSeekBalance,
                reason: .credentialReadFailed
            )
            return
        }

        do {
            let fetchedBalance = try await DeepSeekBalanceAdapter().fetch(apiKey: apiKey)
            guard deepSeekRequestGate.isCurrent(requestGeneration) else { return }
            deepSeekBalance = fetchedBalance
        } catch {
            guard deepSeekRequestGate.isCurrent(requestGeneration) else { return }
            let reason = DeepSeekBalanceAdapter.staleReason(for: error)
            deepSeekBalance = .degraded(from: deepSeekBalance, reason: reason)
        }
    }

    /// OpenRouter 本地旁路采集。普通 API key 只发送给 OpenRouter 官方 `/api/v1/key`。
    private func collectOpenRouter() async {
        let requestGeneration = openRouterRequestGate.begin()
        let apiKey: String
        do {
            guard let key = try OpenRouterKeyStore.read(), !key.isEmpty else {
                guard openRouterRequestGate.isCurrent(requestGeneration) else { return }
                openRouterUsage = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.openRouter, credentialExists: true) else {
                guard openRouterRequestGate.isCurrent(requestGeneration) else { return }
                openRouterUsage = nil
                return
            }
            apiKey = key
        } catch {
            guard openRouterRequestGate.isCurrent(requestGeneration) else { return }
            openRouterUsage = .degraded(from: openRouterUsage, reason: .credentialReadFailed)
            return
        }

        do {
            let fetched = try await OpenRouterUsageAdapter().fetch(apiKey: apiKey)
            guard openRouterRequestGate.isCurrent(requestGeneration) else { return }
            openRouterUsage = fetched
        } catch {
            guard openRouterRequestGate.isCurrent(requestGeneration) else { return }
            openRouterUsage = .degraded(
                from: openRouterUsage,
                reason: OpenRouterUsageAdapter.staleReason(for: error)
            )
        }
    }

    /// xAI API 团队账单旁路。Management Key 与 Team ID 只从本机 Keychain 读取。
    private func collectGrok() async {
        let requestGeneration = grokRequestGate.begin()
        let credentials: GrokManagementCredentials
        do {
            guard let stored = try GrokManagementKeyStore.read(),
                  !stored.managementKey.isEmpty,
                  !stored.teamID.isEmpty else {
                guard grokRequestGate.isCurrent(requestGeneration) else { return }
                grokAPIUsage = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.xAI, credentialExists: true) else {
                guard grokRequestGate.isCurrent(requestGeneration) else { return }
                grokAPIUsage = nil
                return
            }
            credentials = stored
        } catch {
            guard grokRequestGate.isCurrent(requestGeneration) else { return }
            grokAPIUsage = .degraded(from: grokAPIUsage, reason: .credentialReadFailed)
            return
        }

        do {
            let fetched = try await GrokAPIUsageAdapter().fetch(credentials: credentials)
            guard grokRequestGate.isCurrent(requestGeneration) else { return }
            grokAPIUsage = fetched
        } catch {
            guard grokRequestGate.isCurrent(requestGeneration) else { return }
            grokAPIUsage = .degraded(
                from: grokAPIUsage,
                reason: GrokAPIUsageAdapter.staleReason(for: error)
            )
        }
    }

    private func collectDeviceCodingProviders() async -> DeviceCodingCollectionBatch {
        let collector = DeviceCodingQuotaCollector(device: .mac)
        let enabledTools = Set(
            MacCodingProviderPreferences.tools.filter {
                MacCodingProviderPreferences.isEnabled($0)
            }
        )
        let results = await withTaskGroup(
            of: DeviceCodingProviderCollectionResult.self,
            returning: [DeviceCodingProviderCollectionResult].self
        ) { group in
            for tool in enabledTools {
                group.addTask { await self.collectDeviceCodingProvider(tool, collector: collector) }
            }
            var values: [DeviceCodingProviderCollectionResult] = []
            for await value in group { values.append(value) }
            return values
        }
        return DeviceCodingCollectionBatch(results: results)
    }

    private func collectCurrentDeviceCodingProviders() async {
        let generation = deviceCodingRequestGate.begin()
        let batch = await collectDeviceCodingProviders()
        guard deviceCodingRequestGate.isCurrent(generation) else { return }
        let activeTools = Set(
            MacCodingProviderPreferences.tools.filter {
                MacCodingProviderPreferences.isEnabled($0)
            }
        )
        let merged = DeviceCodingCollectionState.merging(
            currentSnapshots: deviceCodingSnapshots,
            currentPendingTools: deviceCodingCloudSyncPendingTools,
            batch: batch,
            activeTools: activeTools,
            latestGenerations: deviceCodingPublishGenerations
        )
        deviceCodingSnapshots = merged.snapshots
        deviceCodingCloudSyncPendingTools = merged.cloudSyncPendingTools
    }

    private func collectCurrentExtendedProviders(force: Bool = false) async {
        for tool in MacExtendedProviderPreferences.tools
        where MacExtendedProviderPreferences.isEnabled(tool, defaults: defaults) {
            await collectExtendedProvider(tool, force: force)
        }
    }

    func isExtendedProviderEnabled(_ tool: ToolKind) -> Bool {
        MacExtendedProviderPreferences.isEnabled(tool, defaults: defaults)
    }

    @discardableResult
    func setExtendedProviderEnabled(_ tool: ToolKind, enabled: Bool) async -> Bool {
        precondition(MacExtendedProviderPreferences.tools.contains(tool) && tool != .copilot)
        MacExtendedProviderPreferences.setEnabled(enabled, for: tool, defaults: defaults)
        if enabled {
            await cloudKitDeletionCoordinator.prepareForEnable(tool)
            await collectExtendedProvider(tool, force: true, allowInteraction: tool == .gemini)
            return true
        }
        extendedRequestGenerations[tool, default: 0] &+= 1
        extendedResults.removeAll { $0.tool == tool }
        if tool == .gemini {
            extendedRemoteLastAttempt.removeValue(forKey: .gemini)
            geminiErrorMessage = nil
            geminiChecking = false
        }
        return await cloudKitDeletionCoordinator.disable(tool)
    }

    func refreshAutomaticProvider(_ provider: PlanProviderKind) async {
        if provider == .antigravity {
            await antigravityController.collect(force: true)
            return
        }
        guard MacExtendedProviderPreferences.tools.contains(provider.toolKind) else {
            await collectNow()
            return
        }
        await collectExtendedProvider(provider.toolKind, force: true, allowInteraction: false)
    }

    func loadGeminiSettings() async {
        let usageSource = geminiUsageSource
        let cookieSource = geminiWebCookieSource
        if usageSource == .web && cookieSource == .auto {
            let discovered = await Task.detached { MacGeminiChromeImporter().profiles() }.value
            if geminiUsageSource == usageSource && geminiWebCookieSource == cookieSource {
                geminiChromeProfiles = discovered
                if geminiChromeProfileID.isEmpty,
                   let preferred = MacGeminiChromeImporter.defaultProfile(discovered) {
                    geminiChromeProfileID = preferred.id
                    defaults.set(preferred.id, forKey: GeminiPreferences.profileKey)
                }
            }
        }
        do {
            geminiHasManualCookie = try MacBrowserCookieAccess.read(allowInteraction: false) {
                try ProviderCredentialStore.read(kind: .geminiWebCookie, allowInteraction: false)?.isEmpty == false
            }
        } catch {
            geminiHasManualCookie = false
        }
    }

    func setGeminiUsageSource(_ value: GeminiUsageSource) {
        guard geminiUsageSource != value else { return }
        geminiUsageSource = value
        defaults.set(value.rawValue, forKey: GeminiPreferences.usageSourceKey)
        invalidateGeminiState()
    }

    func setGeminiWebCookieSource(_ value: GeminiWebCookieSource) {
        guard geminiWebCookieSource != value else { return }
        geminiWebCookieSource = value
        defaults.set(value.rawValue, forKey: GeminiPreferences.cookieSourceKey)
        invalidateGeminiState()
    }

    func setGeminiChromeProfile(_ value: String) {
        guard geminiChromeProfileID != value else { return }
        geminiChromeProfileID = value
        defaults.set(value, forKey: GeminiPreferences.profileKey)
        invalidateGeminiState()
    }

    func saveGeminiManualCookie(_ raw: String) throws {
        let normalized = try GeminiWebCookieHeader.normalize(raw)
        do {
            try ProviderCredentialStore.save(normalized, kind: .geminiWebCookie)
        } catch {
            throw GeminiWebAdapter.FetchError.accessDenied
        }
        geminiHasManualCookie = true
        invalidateGeminiState()
    }

    func deleteGeminiManualCookie() throws {
        do {
            try ProviderCredentialStore.delete(kind: .geminiWebCookie)
        } catch {
            throw GeminiWebAdapter.FetchError.accessDenied
        }
        geminiHasManualCookie = false
        if geminiUsageSource == .web && geminiWebCookieSource == .manual {
            invalidateGeminiState()
        }
    }

    func refreshGemini(allowInteraction: Bool) async {
        await collectExtendedProvider(.gemini, force: true, allowInteraction: allowInteraction)
    }

    private func invalidateGeminiState() {
        extendedRequestGenerations[.gemini, default: 0] &+= 1
        extendedResults.removeAll { $0.tool == .gemini }
        extendedRemoteLastAttempt.removeValue(forKey: .gemini)
        geminiErrorMessage = nil
        geminiChecking = false
    }

    private func collectExtendedProvider(_ tool: ToolKind, force: Bool = false, allowInteraction: Bool = false) async {
        guard MacExtendedProviderPreferences.isEnabled(tool, defaults: defaults) else {
            extendedResults.removeAll { $0.tool == tool }
            return
        }
        if !force, (tool == .copilot || tool == .zed || tool == .gemini),
           let last = extendedRemoteLastAttempt[tool], Date().timeIntervalSince(last) < 5 * 60 {
            return
        }
        if tool == .copilot || tool == .zed || tool == .gemini { extendedRemoteLastAttempt[tool] = Date() }
        extendedRequestGenerations[tool, default: 0] &+= 1
        let generation = extendedRequestGenerations[tool]!
        if tool == .gemini { geminiChecking = true }
        defer {
            if tool == .gemini, extendedRequestGenerations[tool] == generation {
                geminiChecking = false
            }
        }
        await cloudKitDeletionCoordinator.prepareForEnable(tool)

        do {
            let snapshot = try await fetchExtendedProvider(tool, allowInteraction: allowInteraction)
            guard extendedRequestGenerations[tool] == generation else { return }
            if tool == .gemini { geminiErrorMessage = nil }
            let result: QuotaCollector.Result
            do {
                try await CloudKitSync().save(snapshot)
                result = .init(tool: tool, outcome: .ok, snapshot: snapshot)
            } catch {
                result = .init(tool: tool, outcome: .writeFailed, snapshot: snapshot)
            }
            publishExtendedResult(result)
        } catch {
            guard extendedRequestGenerations[tool] == generation else { return }
            if tool == .gemini {
                geminiErrorMessage = Self.geminiErrorMessage(for: error)
            }
            if Self.extendedProviderUnavailable(error) {
                publishExtendedResult(.init(tool: tool, outcome: .skipped, snapshot: nil))
                return
            }
            let reason = Self.extendedStaleReason(error)
            let expectedSource = extendedSource(tool)
            let cachedInMemory = extendedResults.first(where: { $0.tool == tool })?.snapshot
            let fallbackInMemory = cachedInMemory.flatMap {
                ($0.source == expectedSource && (!$0.windows.isEmpty || $0.confidence != .unknown)) ? $0 : nil
            }
            let cloudExisting = ((try? await CloudKitSync().fetch(tool: tool)) ?? nil)
                .flatMap { $0.source == expectedSource ? $0 : nil }
            let existing = cloudExisting ?? fallbackInMemory
            let degraded = existing?.markedStale(reason: reason)
                ?? .unknown(tool: tool, source: expectedSource, reason: reason)
            do {
                try await CloudKitSync().save(degraded)
                publishExtendedResult(.init(tool: tool, outcome: .degraded, snapshot: degraded))
            } catch {
                publishExtendedResult(.init(tool: tool, outcome: .writeFailed, snapshot: degraded))
            }
        }
    }

    private func publishExtendedResult(_ result: QuotaCollector.Result) {
        extendedResults.removeAll { $0.tool == result.tool }
        extendedResults.append(result)
    }

    private func fetchExtendedProvider(_ tool: ToolKind, allowInteraction: Bool) async throws -> QuotaSnapshot {
        switch tool {
        case .copilot:
            guard let token = try ProviderCredentialStore.read(kind: .copilot), !token.isEmpty else {
                throw CopilotUsageAdapter.FetchError.unauthorized
            }
            return try await CopilotUsageAdapter().fetch(token: token)
        case .windsurf:
            return try WindsurfLocalAdapter().fetch()
        case .jetBrainsAI:
            return try JetBrainsAILocalAdapter().fetch()
        case .zed:
            let adapter = ZedUsageAdapter()
            return try await adapter.fetch(credentials: adapter.resolveCredentials())
        case .gemini:
            switch geminiUsageSource {
            case .cli:
                let adapter = GeminiCLIAdapter()
                return try await adapter.fetch(credentials: adapter.resolveCredentials())
            case .web:
                let cookie: String
                switch geminiWebCookieSource {
                case .manual:
                    let stored: String?
                    do {
                        stored = try MacBrowserCookieAccess.read(allowInteraction: allowInteraction) {
                            try ProviderCredentialStore.read(kind: .geminiWebCookie, allowInteraction: allowInteraction)
                        }
                    } catch {
                        throw GeminiWebAdapter.FetchError.accessDenied
                    }
                    guard let stored, !stored.isEmpty else {
                        throw GeminiWebAdapter.FetchError.missingCookie
                    }
                    geminiHasManualCookie = true
                    cookie = stored
                case .auto:
                    if geminiChromeProfileID.isEmpty {
                        let discovered = await Task.detached { MacGeminiChromeImporter().profiles() }.value
                        geminiChromeProfiles = discovered
                        guard let preferred = MacGeminiChromeImporter.defaultProfile(discovered) else {
                            throw GeminiWebAdapter.FetchError.missingCookie
                        }
                        geminiChromeProfileID = preferred.id
                        defaults.set(preferred.id, forKey: GeminiPreferences.profileKey)
                    }
                    let selectedProfile = geminiChromeProfileID
                    cookie = try await Task.detached {
                        try MacGeminiChromeImporter().cookies(
                            profileID: selectedProfile,
                            allowInteraction: allowInteraction
                        )
                    }.value
                }
                return try await GeminiWebAdapter().fetch(cookie: cookie)
            }
        default:
            throw ExtendedProviderError.unsupported
        }
    }

    private enum ExtendedProviderError: Error { case unsupported }

    private static func extendedProviderUnavailable(_ error: Error) -> Bool {
        switch error {
        case WindsurfLocalAdapter.FetchError.notFound,
             JetBrainsAILocalAdapter.FetchError.notFound,
             ZedUsageAdapter.FetchError.notFound,
             GeminiCLIAdapter.FetchError.notFound,
             GeminiWebAdapter.FetchError.missingCookie:
            true
        default: false
        }
    }

    private static func extendedStaleReason(_ error: Error) -> QuotaStaleReason {
        switch error {
        case is CopilotUsageAdapter.FetchError: CopilotUsageAdapter.staleReason(for: error)
        case is ZedUsageAdapter.FetchError: ZedUsageAdapter.staleReason(for: error)
        case is GeminiCLIAdapter.FetchError: GeminiCLIAdapter.staleReason(for: error)
        case is GeminiWebAdapter.FetchError: GeminiWebAdapter.staleReason(for: error)
        case let failure as ProviderRequestFailure: failure.reason
        case WindsurfLocalAdapter.FetchError.database: .credentialReadFailed
        case WindsurfLocalAdapter.FetchError.decode: .responseChanged
        case JetBrainsAILocalAdapter.FetchError.unreadable: .credentialReadFailed
        case JetBrainsAILocalAdapter.FetchError.decode: .responseChanged
        default: .unknownFailure
        }
    }

    private func extendedSource(_ tool: ToolKind) -> String {
        switch tool {
        case .copilot: CopilotUsageAdapter.source
        case .windsurf: WindsurfLocalAdapter.source
        case .jetBrainsAI: JetBrainsAILocalAdapter.source
        case .zed: ZedUsageAdapter.source
        case .gemini: geminiUsageSource == .web ? GeminiWebAdapter.source : GeminiCLIAdapter.source
        default: "unsupported"
        }
    }

    private static func geminiErrorMessage(for error: Error) -> String {
        switch error {
        case GeminiWebAdapter.FetchError.missingCookie:
            return L10n.string("未找到 Gemini 登录会话，请在所选 Chrome 配置中登录 gemini.google.com/usage，或切换为手动 Cookie。")
        case GeminiWebAdapter.FetchError.accessDenied:
            return L10n.string("无法读取 Chrome 或钥匙串中的 Gemini 凭据，请允许钥匙串访问后重试。")
        case GeminiWebAdapter.FetchError.invalidCookie:
            return L10n.string("Cookie 格式无效，请复制完整的 Cookie header，且不要包含换行。")
        case GeminiWebAdapter.FetchError.authExpired:
            return L10n.string("Gemini 网页会话已过期，请在 Chrome 重新登录 gemini.google.com/usage 或更新手动 Cookie。")
        case GeminiWebAdapter.FetchError.noUsageWindows:
            return L10n.string("当前 Google 账号未返回 Gemini 用量窗口。请确认账号已登录且支持用量查看。")
        case GeminiWebAdapter.FetchError.transport:
            return L10n.string("暂时无法连接 Gemini 网页，请检查网络后重试。")
        case GeminiWebAdapter.FetchError.httpStatus(let code):
            return L10n.format("Gemini 网页返回 HTTP %d，请稍后重试。", code)
        case GeminiWebAdapter.FetchError.decode:
            return L10n.string("Gemini 网页响应格式已变化，暂时无法解析。")
        case GeminiCLIAdapter.FetchError.notFound:
            return L10n.string("未找到 ~/.gemini/oauth_creds.json，请先在终端运行 gemini 登录。")
        case GeminiCLIAdapter.FetchError.unsupportedAuthType(let type):
            return L10n.format("当前 Gemini CLI 认证模式为 %@，仅支持 Google OAuth 登录。", type)
        case GeminiCLIAdapter.FetchError.credentialReadFailed:
            return L10n.string("无法读取 ~/.gemini/oauth_creds.json。")
        case GeminiCLIAdapter.FetchError.tokenExpired, GeminiCLIAdapter.FetchError.unauthorized:
            return L10n.string("Gemini CLI 登录令牌已失效，请在终端运行 gemini 刷新登录后重试。")
        case GeminiCLIAdapter.FetchError.transport:
            return L10n.string("暂时无法连接 Cloud Code Assist，请检查网络后重试。")
        case GeminiCLIAdapter.FetchError.httpStatus(let code):
            return L10n.format("Cloud Code Assist 返回 HTTP %d，请稍后重试。", code)
        case GeminiCLIAdapter.FetchError.decode:
            return L10n.string("Gemini CLI 额度响应格式已变化，暂时无法解析。")
        case let failure as ProviderRequestFailure:
            return failure.isRateLimited
                ? L10n.string("Gemini 请求过于频繁，请稍后重试。")
                : L10n.string("Gemini 服务暂时不可用，请稍后重试。")
        default:
            return L10n.string("Gemini 额度刷新失败，请稍后重试。")
        }
    }

    private func collectDeviceCodingProvider(
        _ tool: ToolKind,
        collector: DeviceCodingQuotaCollector = DeviceCodingQuotaCollector(device: .mac)
    ) async -> DeviceCodingProviderCollectionResult {
        let publishGeneration = beginDeviceCodingPublishRequest(for: tool)
        do {
            guard let credential = try MacCodingCredentialResolver.resolve(
                tool: tool, manualRegion: MacCodingProviderPreferences.region(tool)
            ) else { return .unavailable(tool, generation: publishGeneration) }
            if tool == .miniMax {
                miniMaxStatus.source = credential.source.rawValue
                miniMaxStatus.region = credential.region
                miniMaxStatus.credentialAvailable = true
                persistMiniMaxStatus()
            }
            let activeCollector = collector.observingQuery { [weak self] error in
                await self?.recordMiniMaxQuery(error, tool: tool, generation: publishGeneration)
            }
            switch await activeCollector.refresh(tool: tool, credential: credential) {
            case .snapshot(let snapshot, let cloudSync):
                if tool == .miniMax, deviceCodingPublishGenerations[tool] == publishGeneration,
                   snapshot.confidence == .fresh {
                    miniMaxStatus.lastSuccess = snapshot.updatedAt
                    persistMiniMaxStatus()
                }
                return .collected(
                    DeviceCodingCollectedValue(snapshot: snapshot, cloudSync: cloudSync),
                    generation: publishGeneration
                )
            case .superseded:
                return .superseded(tool, generation: publishGeneration)
            }
        } catch {
            switch await collector.credentialReadFailed(tool: tool) {
            case .snapshot(let snapshot, let cloudSync):
                return .collected(
                    DeviceCodingCollectedValue(snapshot: snapshot, cloudSync: cloudSync),
                    generation: publishGeneration
                )
            case .superseded:
                return .superseded(tool, generation: publishGeneration)
            }
        }
    }

    func inspectMiniMaxConfiguration() {
        do {
            let credential = try MacCodingCredentialResolver.resolve(tool: .miniMax,
                manualRegion: MacCodingProviderPreferences.region(.miniMax))
            miniMaxStatus.credentialAvailable = credential != nil
            miniMaxStatus.source = credential?.source.rawValue
            miniMaxStatus.region = credential?.region
            if miniMaxStatus.issue == .credentialRead { miniMaxStatus.issue = nil }
        } catch { miniMaxStatus.issue = .credentialRead; miniMaxStatus.credentialAvailable = false }
        persistMiniMaxStatus()
    }
    private func recordMiniMaxQuery(_ error: Error?, tool: ToolKind, generation: UInt64) {
        guard tool == .miniMax, deviceCodingPublishGenerations[tool] == generation else { return }
        miniMaxStatus.receive(error)
        persistMiniMaxStatus()
    }
    private func persistMiniMaxStatus() {
        do { defaults.set(try JSONEncoder().encode(miniMaxStatus), forKey: "miniMaxQueryStatus.v1") }
        catch { miniMaxStatus.issue = .storage }
    }

    private func beginDeviceCodingPublishRequest(for tool: ToolKind) -> UInt64 {
        deviceCodingPublishGenerations[tool, default: 0] &+= 1
        return deviceCodingPublishGenerations[tool, default: 0]
    }

    private func collectKimiAPI() async {
        let generation = kimiAPIRequestGate.begin()
        let region = ManualProviderPreferences.region(for: .kimiAPI, defaults: defaults)
        let key: String
        do {
            guard let stored = try ProviderCredentialStore.read(kind: .kimiAPI), !stored.isEmpty else {
                guard kimiAPIRequestGate.isCurrent(generation) else { return }
                kimiAPIBalance = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.kimiAPI, credentialExists: true, defaults: defaults) else {
                guard kimiAPIRequestGate.isCurrent(generation) else { return }
                kimiAPIBalance = nil
                return
            }
            key = stored
        } catch {
            guard kimiAPIRequestGate.isCurrent(generation) else { return }
            kimiAPIBalance = .degraded(from: kimiAPIBalance, region: region, reason: .credentialReadFailed)
            return
        }
        do {
            let fetched = try await KimiAPIBalanceAdapter(region: region).fetch(apiKey: key)
            guard kimiAPIRequestGate.isCurrent(generation) else { return }
            kimiAPIBalance = fetched
        } catch {
            guard kimiAPIRequestGate.isCurrent(generation) else { return }
            kimiAPIBalance = .degraded(from: kimiAPIBalance, region: region,
                                       reason: KimiAPIBalanceAdapter.staleReason(for: error))
        }
    }

    private func collectOpenAIAPI() async {
        let generation = openAIAPIRequestGate.begin()
        let key: String
        do {
            guard let stored = try ProviderCredentialStore.read(kind: .openAIAdmin), !stored.isEmpty else {
                guard openAIAPIRequestGate.isCurrent(generation) else { return }
                openAIAPIUsage = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.openAIAPI, credentialExists: true, defaults: defaults) else {
                guard openAIAPIRequestGate.isCurrent(generation) else { return }
                openAIAPIUsage = nil
                return
            }
            key = stored
        } catch {
            guard openAIAPIRequestGate.isCurrent(generation) else { return }
            openAIAPIUsage = .degraded(
                from: openAIAPIUsage,
                source: OpenAIAPICostAdapter.source,
                reason: .credentialReadFailed
            )
            return
        }
        do {
            let fetched = try await OpenAIAPICostAdapter().fetch(adminKey: key)
            guard openAIAPIRequestGate.isCurrent(generation) else { return }
            openAIAPIUsage = fetched
        } catch {
            guard openAIAPIRequestGate.isCurrent(generation) else { return }
            openAIAPIUsage = .degraded(
                from: openAIAPIUsage,
                source: OpenAIAPICostAdapter.source,
                reason: OpenAIAPICostAdapter.staleReason(for: error)
            )
        }
    }

    private func collectAnthropicAPI() async {
        let generation = anthropicAPIRequestGate.begin()
        let key: String
        do {
            guard let stored = try ProviderCredentialStore.read(kind: .anthropicAdmin), !stored.isEmpty else {
                guard anthropicAPIRequestGate.isCurrent(generation) else { return }
                anthropicAPIUsage = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.anthropicAPI, credentialExists: true, defaults: defaults) else {
                guard anthropicAPIRequestGate.isCurrent(generation) else { return }
                anthropicAPIUsage = nil
                return
            }
            key = stored
        } catch {
            guard anthropicAPIRequestGate.isCurrent(generation) else { return }
            anthropicAPIUsage = .degraded(
                from: anthropicAPIUsage,
                source: AnthropicAPICostAdapter.source,
                reason: .credentialReadFailed
            )
            return
        }
        do {
            let fetched = try await AnthropicAPICostAdapter().fetch(adminKey: key)
            guard anthropicAPIRequestGate.isCurrent(generation) else { return }
            anthropicAPIUsage = fetched
        } catch {
            guard anthropicAPIRequestGate.isCurrent(generation) else { return }
            anthropicAPIUsage = .degraded(
                from: anthropicAPIUsage,
                source: AnthropicAPICostAdapter.source,
                reason: AnthropicAPICostAdapter.staleReason(for: error)
            )
        }
    }

    private func collectCursorTeam(force: Bool = false) async {
        if !force, let last = cursorTeamLastAttemptAt,
           Date().timeIntervalSince(last) < Self.cursorTeamInterval { return }
        cursorTeamLastAttemptAt = Date()
        let generation = cursorTeamRequestGate.begin()
        let key: String
        do {
            guard let stored = try ProviderCredentialStore.read(kind: .cursorAdmin), !stored.isEmpty else {
                guard cursorTeamRequestGate.isCurrent(generation) else { return }
                cursorTeamUsage = nil
                return
            }
            guard ManualProviderPreferences.isEnabled(.cursorTeam, credentialExists: true, defaults: defaults) else {
                guard cursorTeamRequestGate.isCurrent(generation) else { return }
                cursorTeamUsage = nil
                return
            }
            key = stored
        } catch {
            guard cursorTeamRequestGate.isCurrent(generation) else { return }
            cursorTeamUsage = .degraded(from: cursorTeamUsage, reason: .credentialReadFailed)
            return
        }
        do {
            let fetched = try await CursorTeamUsageAdapter().fetch(adminKey: key)
            guard cursorTeamRequestGate.isCurrent(generation) else { return }
            cursorTeamUsage = fetched
        } catch {
            guard cursorTeamRequestGate.isCurrent(generation) else { return }
            cursorTeamUsage = .degraded(
                from: cursorTeamUsage,
                reason: CursorTeamUsageAdapter.staleReason(for: error)
            )
        }
    }

    func manualProviderState(_ provider: ManualProviderKind) -> ProviderConnectionState {
        do {
            let hasCredential = try macProviderCredentialExists(provider)
            let enabled = ManualProviderPreferences.isEnabled(
                provider, credentialExists: hasCredential, defaults: defaults
            )
            let fact: (DataConfidence?, QuotaStaleReason?)
            switch provider {
            case .typesafe: return typeSafeController.state
            case .perplexity: return perplexityController.state
            case .kimiCode, .glmCoding, .miniMax:
                let snapshot = deviceCodingSnapshots.first { $0.tool == provider.toolKind }
                fact = (snapshot?.confidence, snapshot?.staleReason)
            case .kimiAPI:
                fact = (kimiAPIBalance?.confidence, kimiAPIBalance?.staleReason)
            case .deepSeek:
                fact = (deepSeekBalance?.confidence, deepSeekBalance?.staleReason)
            case .openRouter:
                fact = (openRouterUsage?.confidence, openRouterUsage?.staleReason)
            case .xAI:
                fact = (grokAPIUsage?.confidence, grokAPIUsage?.staleReason)
            case .openAIAPI:
                fact = (openAIAPIUsage?.confidence, openAIAPIUsage?.staleReason)
            case .anthropicAPI:
                fact = (anthropicAPIUsage?.confidence, anthropicAPIUsage?.staleReason)
            case .cursorTeam:
                fact = (cursorTeamUsage?.confidence, cursorTeamUsage?.staleReason)
            case .copilot:
                let snapshot = extendedResults.first(where: { $0.tool == .copilot })?.snapshot
                fact = (snapshot?.confidence, snapshot?.staleReason)
            }
            return .resolved(
                hasCredential: hasCredential,
                isEnabled: enabled,
                confidence: fact.0,
                staleReason: fact.1
            )
        } catch {
            return .storageFailure
        }
    }

    func automaticPlanProviderState(_ provider: PlanProviderKind) -> ProviderConnectionState {
        if provider == .antigravity { return antigravityController.state }
        guard provider.collectionMode == .macAutomatic else { return .unconfigured }
        if MacExtendedProviderPreferences.tools.contains(provider.toolKind) {
            guard MacExtendedProviderPreferences.isEnabled(provider.toolKind, defaults: defaults) else { return .disabled }
            if provider == .gemini && geminiChecking { return .checking }
            guard let result = extendedResults.first(where: { $0.tool == provider.toolKind }) else {
                return isCollecting ? .checking : .unconfigured
            }
            if result.outcome == .skipped { return .unconfigured }
            guard let snapshot = result.snapshot else { return .pendingVerification(.unknownFailure) }
            let confidence: DataConfidence = Date().timeIntervalSince(snapshot.updatedAt) > Self.staleThreshold
                ? .stale
                : snapshot.confidence
            return .resolved(hasCredential: true, isEnabled: true, confidence: confidence,
                             staleReason: snapshot.staleReason)
        }
        if ProcessInfo.processInfo.arguments.contains("--agentmeter-screenshot-provider-settings") {
            return switch provider {
            case .chatGPT, .cursor: .connected
            default: .pendingVerification(.networkFailure)
            }
        }
        guard let result = results.first(where: { $0.tool == provider.toolKind }) else {
            return isCollecting ? .checking : .unconfigured
        }
        if result.outcome == .skipped { return .unconfigured }
        guard let snapshot = result.snapshot else {
            return .pendingVerification(.unknownFailure)
        }
        let confidence: DataConfidence = Date().timeIntervalSince(snapshot.updatedAt) > Self.staleThreshold
            ? .stale
            : snapshot.confidence
        return ProviderConnectionState.resolved(
            hasCredential: true,
            isEnabled: true,
            confidence: confidence,
            staleReason: snapshot.staleReason
        )
    }

    func isVisibleOnMain(_ tool: ToolKind) -> Bool {
        guard let item = MacDisplayItemID.item(for: tool) else { return true }
        return isDisplayItemVisible(item)
    }

    func isDisplayItemVisible(_ item: MacDisplayItemID) -> Bool {
        !hiddenDisplayItems.contains(item)
    }

    func setDisplayItemVisible(_ item: MacDisplayItemID, visible: Bool) {
        if visible { hiddenDisplayItems.remove(item) }
        else { hiddenDisplayItems.insert(item) }
        MacDisplayPreferences.saveHidden(hiddenDisplayItems, defaults: defaults)
        if item == .codex { showsChatGPTOnMain = visible }
        if item == .claudeCode { showsClaudeOnMain = visible }
    }

    func setDisplayOrder(_ items: [MacDisplayItemID]) {
        displayOrder = items
        MacDisplayPreferences.saveOrder(items, defaults: defaults)
        let legacyTools = items.compactMap(\.toolKind).filter { Self.tools.contains($0) }
        setToolOrder(legacyTools)
    }

    @discardableResult
    func refreshManualProvider(_ provider: ManualProviderKind) async -> ProviderConnectionState {
        switch provider {
        case .perplexity:
            await perplexityController.collect(allowInteraction: true)
        case .typesafe:
            await typeSafeController.collect(allowInteraction: true)
        case .kimiCode, .glmCoding, .miniMax:
            guard let tool = provider.toolKind else { break }
            await cloudKitDeletionCoordinator.prepareForEnable(tool)
            let result = await collectDeviceCodingProvider(tool)
            guard deviceCodingPublishGenerations[tool] == result.generation else {
                break
            }
            if case .collected(let value, _) = result {
                deviceCodingSnapshots.removeAll { $0.tool == tool }
                deviceCodingSnapshots.append(value.snapshot)
                if value.cloudSync == .pending {
                    deviceCodingCloudSyncPendingTools.insert(tool)
                } else {
                    deviceCodingCloudSyncPendingTools.remove(tool)
                }
            }
        case .kimiAPI:
            await collectKimiAPI()
        case .deepSeek:
            await collectDeepSeek()
        case .openRouter:
            await collectOpenRouter()
        case .xAI:
            await collectGrok()
        case .openAIAPI:
            await collectOpenAIAPI()
        case .anthropicAPI:
            await collectAnthropicAPI()
        case .cursorTeam:
            await collectCursorTeam(force: true)
        case .copilot:
            await collectExtendedProvider(.copilot, force: true)
        }
        return manualProviderState(provider)
    }

    @discardableResult
    func disableManualProvider(_ provider: ManualProviderKind) async -> Bool {
        ManualProviderPreferences.setEnabled(false, for: provider, defaults: defaults)
        switch provider {
        case .perplexity:
            perplexityController.setEnabled(false)
        case .typesafe:
            typeSafeController.setEnabled(false)
        case .kimiCode, .glmCoding, .miniMax:
            guard let tool = provider.toolKind else { return true }
            _ = deviceCodingRequestGate.begin()
            _ = beginDeviceCodingPublishRequest(for: tool)
            deviceCodingSnapshots.removeAll { $0.tool == tool }
            deviceCodingCloudSyncPendingTools.remove(tool)
            return await cloudKitDeletionCoordinator.disable(tool)
        case .kimiAPI:
            _ = kimiAPIRequestGate.begin()
            kimiAPIBalance = nil
        case .deepSeek:
            _ = deepSeekRequestGate.begin()
            deepSeekBalance = nil
        case .openRouter:
            _ = openRouterRequestGate.begin()
            openRouterUsage = nil
        case .xAI:
            _ = grokRequestGate.begin()
            grokAPIUsage = nil
        case .openAIAPI:
            _ = openAIAPIRequestGate.begin()
            openAIAPIUsage = nil
        case .anthropicAPI:
            _ = anthropicAPIRequestGate.begin()
            anthropicAPIUsage = nil
        case .cursorTeam:
            _ = cursorTeamRequestGate.begin()
            cursorTeamLastAttemptAt = nil
            cursorTeamUsage = nil
        case .copilot:
            extendedResults.removeAll { $0.tool == .copilot }
            return await cloudKitDeletionCoordinator.disable(.copilot)
        }
        return true
    }

    private func resumePendingCloudKitDeletions() async {
        for tool in MacPendingCloudKitDeletionPreferences.tools(defaults: defaults) {
            let enabled = MacExtendedProviderPreferences.tools.contains(tool)
                ? MacExtendedProviderPreferences.isEnabled(tool, defaults: defaults)
                : ManualProviderKind(rawValue: tool.rawValue).map {
                    ManualProviderPreferences.isEnabled($0, credentialExists: false, defaults: defaults)
                } ?? false
            if enabled {
                await cloudKitDeletionCoordinator.prepareForEnable(tool)
            } else {
                await cloudKitDeletionCoordinator.resumePendingDeletion(tool)
            }
        }
    }

    func isDeviceCodingCloudSyncPending(_ tool: ToolKind) -> Bool {
        deviceCodingCloudSyncPendingTools.contains(tool)
    }

    private func macProviderCredentialExists(_ provider: ManualProviderKind) throws -> Bool {
        switch provider {
        case .typesafe, .perplexity: return true // The controller resolves state without reading browser secrets.
        case .kimiCode, .glmCoding, .miniMax:
            guard let tool = provider.toolKind else { return false }
            return try MacCodingCredentialResolver.resolve(
                tool: tool,
                manualRegion: ManualProviderPreferences.region(for: provider, defaults: defaults)
            ) != nil
        case .kimiAPI:
            return try ProviderCredentialStore.read(kind: .kimiAPI)?.isEmpty == false
        case .deepSeek:
            return try DeepSeekKeyStore.read()?.isEmpty == false
        case .openRouter:
            return try OpenRouterKeyStore.read()?.isEmpty == false
        case .xAI:
            return try GrokManagementKeyStore.read() != nil
        case .openAIAPI:
            return try ProviderCredentialStore.read(kind: .openAIAdmin)?.isEmpty == false
        case .anthropicAPI:
            return try ProviderCredentialStore.read(kind: .anthropicAdmin)?.isEmpty == false
        case .cursorTeam:
            return try ProviderCredentialStore.read(kind: .cursorAdmin)?.isEmpty == false
        case .copilot:
            return try ProviderCredentialStore.read(kind: .copilot)?.isEmpty == false
        }
    }

    func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            // 失败就回读真实状态,不假装成功
        }
        loginItemEnabled = (SMAppService.mainApp.status == .enabled)
        if let data = defaults.data(forKey: "miniMaxQueryStatus.v1") {
            do { self.miniMaxStatus = try JSONDecoder().decode(MacPlanQueryStatus.self, from: data) }
            catch { self.miniMaxStatus.issue = .storage }
        }
    }

    // MARK: - 给 UI / 菜单栏 label

    var snapshots: [QuotaSnapshot] {
        results.compactMap(\.snapshot)
            + deviceCodingSnapshots
            + extendedResults.compactMap(\.snapshot)
            + arkPlanController.snapshots
            + [antigravityController.currentSnapshot].compactMap { $0 }
    }

    var activeHealthIssues: [MacHealthIssue] {
        var issues: [MacHealthIssue] = []

        for result in results {
            guard let item = MacDisplayItemID.item(for: result.tool) else { continue }
            issues.append(contentsOf: MacHealthIssueBuilder.codingIssues(
                item: item,
                outcome: result.outcome,
                snapshot: result.snapshot
            ))
        }

        for snapshot in deviceCodingSnapshots + arkPlanController.snapshots {
            guard let item = MacDisplayItemID.item(for: snapshot.tool) else { continue }
            let outcome: QuotaCollector.Outcome = snapshot.confidence == .fresh ? .ok : .degraded
            issues.append(contentsOf: MacHealthIssueBuilder.codingIssues(
                item: item,
                outcome: outcome,
                snapshot: snapshot,
                cloudSyncPending: deviceCodingCloudSyncPendingTools.contains(snapshot.tool) || arkPlanController.pending.contains(snapshot.tool)
            ))
        }

        for result in extendedResults {
            guard let item = MacDisplayItemID.item(for: result.tool) else { continue }
            issues.append(contentsOf: MacHealthIssueBuilder.codingIssues(
                item: item, outcome: result.outcome, snapshot: result.snapshot
            ))
        }

        appendLocalHealthIssue(
            &issues, item: .kimiAPI, provider: .kimiAPI,
            confidence: kimiAPIBalance?.confidence, staleReason: kimiAPIBalance?.staleReason
        )
        appendLocalHealthIssue(
            &issues, item: .deepSeek, provider: .deepSeek,
            confidence: deepSeekBalance?.confidence, staleReason: deepSeekBalance?.staleReason
        )
        appendLocalHealthIssue(
            &issues, item: .openRouter, provider: .openRouter,
            confidence: openRouterUsage?.confidence, staleReason: openRouterUsage?.staleReason
        )
        appendLocalHealthIssue(
            &issues, item: .xAI, provider: .xAI,
            confidence: grokAPIUsage?.confidence, staleReason: grokAPIUsage?.staleReason
        )
        appendLocalHealthIssue(
            &issues, item: .openAIAPI, provider: .openAIAPI,
            confidence: openAIAPIUsage?.confidence, staleReason: openAIAPIUsage?.staleReason
        )
        appendLocalHealthIssue(
            &issues, item: .anthropicAPI, provider: .anthropicAPI,
            confidence: anthropicAPIUsage?.confidence, staleReason: anthropicAPIUsage?.staleReason
        )
        appendLocalHealthIssue(
            &issues, item: .cursorTeam, provider: .cursorTeam,
            confidence: cursorTeamUsage?.confidence, staleReason: cursorTeamUsage?.staleReason
        )

        appendLocalHealthIssue(
            &issues, item: .typesafe, provider: .typesafe,
            confidence: typesafeUsage?.confidence, staleReason: typesafeUsage?.failure?.staleReason
        )

        appendLocalHealthIssue(&issues, item: .perplexity, provider: .perplexity,
            confidence: perplexityUsage?.confidence, staleReason: perplexityUsage?.failure?.staleReason)
        let normalized = MacHealthIssueBuilder.normalized(issues, displayOrder: displayOrder)
        let visibleItems = Set(MacDisplayItemID.allCases.filter(isDisplayItemVisible))
        return MacHealthIssueBuilder.applyingDisplayVisibility(
            normalized,
            visibleItems: visibleItems
        )
    }

    private func appendLocalHealthIssue(
        _ issues: inout [MacHealthIssue],
        item: MacDisplayItemID,
        provider: ManualProviderKind,
        confidence: DataConfidence?,
        staleReason: QuotaStaleReason?
    ) {
        let enabledKey = ManualProviderPreferences.enabledKey(provider)
        let isEnabled = defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
        guard let confidence,
              let issue = MacHealthIssueBuilder.localIssue(
                item: item,
                isEnabled: isEnabled,
                confidence: confidence,
                staleReason: staleReason
              ) else { return }
        issues.append(issue)
    }

    var orderedTools: [ToolKind] {
        let savedTools = displayOrder.compactMap(\.toolKind).filter { Self.tools.contains($0) }
        let missingTools = Self.tools.filter { !savedTools.contains($0) }
        return savedTools + missingTools
    }

    func orderedSnapshots(_ input: [QuotaSnapshot]? = nil) -> [QuotaSnapshot] {
        let order = orderedTools
        let source = input ?? snapshots
        let mainVisible = source.filter { isVisibleOnMain($0.tool) }
        let visible = hidesInactiveTools ? mainVisible.filter { !$0.isInactive() } : mainVisible
        return visible.sorted { lhs, rhs in
            let lhsIndex = order.firstIndex(of: lhs.tool) ?? order.count
            let rhsIndex = order.firstIndex(of: rhs.tool) ?? order.count
            if lhsIndex == rhsIndex {
                return displayName(for: lhs.tool) < displayName(for: rhs.tool)
            }
            return lhsIndex < rhsIndex
        }
    }

    var hasMainVisibilityFilteredSnapshots: Bool {
        MacDisplayItemID.allCases.contains { hasData(for: $0) && !isDisplayItemVisible($0) }
    }

    var hasMainVisibleSnapshotsBeforeInactiveFilter: Bool {
        MacDisplayItemID.allCases.contains { hasData(for: $0) && isDisplayItemVisible($0) }
    }

    func orderedVisibleDisplayItems() -> [MacDisplayItemID] {
        displayOrder.filter { item in
            guard isDisplayItemVisible(item), hasData(for: item) else { return false }
            if item == .antigravity, hidesInactiveTools, let quota = antigravityController.quota {
                return Date().timeIntervalSince(quota.updatedAt) <= QuotaSnapshot.inactiveHideThreshold
            }
            guard hidesInactiveTools, let snapshot = snapshot(for: item) else { return true }
            return !snapshot.isInactive()
        }
    }

    func snapshot(for item: MacDisplayItemID) -> QuotaSnapshot? {
        guard let tool = item.toolKind else { return nil }
        return snapshots.first { $0.tool == tool }
    }

    func hasData(for item: MacDisplayItemID) -> Bool {
        if snapshot(for: item) != nil { return true }
        return switch item {
        case .openAIAPI: openAIAPIUsage != nil
        case .anthropicAPI: anthropicAPIUsage != nil
        case .kimiAPI: kimiAPIBalance != nil
        case .deepSeek: deepSeekBalance != nil
        case .openRouter: openRouterUsage != nil
        case .xAI: grokAPIUsage != nil
        case .cursorTeam: cursorTeamUsage != nil
        case .typesafe: typesafeUsage != nil
        case .perplexity: perplexityUsage != nil
        case .antigravity: antigravityController.enabled
        default: false
        }
    }

    func setToolOrder(_ tools: [ToolKind]) {
        toolDisplayOrder = tools.map(\.rawValue).joined(separator: ",")
    }

    func isStale(_ s: QuotaSnapshot) -> Bool {
        s.confidence != .fresh || Date().timeIntervalSince(s.updatedAt) > Self.staleThreshold
    }

    var preferredSnapshot: QuotaSnapshot? {
        let snaps = orderedSnapshots()
        guard !snaps.isEmpty else { return nil }
        return snaps.first { preferredStatusWindow(in: $0) != nil } ?? snaps.first
    }

    var statusText: String {
        guard showsStatusPercentage else { return "" }
        guard let s = preferredSnapshot, let w = preferredStatusWindow(in: s) else { return "—" }
        return "\(Int(w.remainingPercent.rounded()))%"
    }

    var statusSymbol: String {
        guard let s = preferredSnapshot else { return "gauge" }
        return isStale(s) ? "exclamationmark.triangle" : "gauge"
    }

    /// 菜单栏默认展示 5 小时窗口的剩余额度;缺 5h 时才回落到最紧窗口。
    func preferredStatusWindow(in snapshot: QuotaSnapshot) -> QuotaWindow? {
        Self.preferredStatusWindow(
            in: snapshot,
            antigravityQuota: snapshot.tool == .antigravity ? antigravityController.quota : nil
        )
    }

    static func preferredStatusWindow(
        in snapshot: QuotaSnapshot,
        antigravityQuota: MacAntigravityQuota? = nil
    ) -> QuotaWindow? {
        if snapshot.tool == .antigravity {
            if let bucketID = antigravityQuota?.preferredFiveHourBucketID,
               let match = snapshot.windows.first(where: { $0.antigravityBucket?.id == bucketID }) {
                return match
            }
            if let match = preferredAntigravityFiveHourWindow(in: snapshot) {
                return match
            }
            return snapshot.tightestWindow
        }
        return snapshot.window(.fiveHour) ?? snapshot.tightestWindow
    }

    private static func preferredAntigravityFiveHourWindow(in snapshot: QuotaSnapshot) -> QuotaWindow? {
        let isFiveHour: (QuotaWindow) -> Bool = { window in
            if window.kind == .fiveHour { return true }
            guard let bucket = window.antigravityBucket else { return false }
            return AntigravityBucketDisplay.bucketRank(label: bucket.label, id: bucket.id) == 0
        }
        if let geminiMatch = snapshot.windows.first(where: {
            guard let group = $0.antigravityBucket?.group else { return false }
            return MacAntigravityQuota.isGeminiGroup(group) && isFiveHour($0)
        }) {
            return geminiMatch
        }
        return snapshot.windows.first(where: isFiveHour)
    }

    func refreshAntigravity(force: Bool = true) async {
        await antigravityController.collect(force: force)
        if fiveHourResetNotificationsEnabled {
            await resetNotificationScheduler.scheduleResetAlerts(for: snapshots)
        }
    }

    private func handleFiveHourResetNotificationSettingChange(_ enabled: Bool) async {
        if enabled {
            await resetNotificationScheduler.scheduleResetAlerts(for: snapshots)
        } else {
            await resetNotificationScheduler.cancelResetAlerts()
        }
    }

    private func displayName(for tool: ToolKind) -> String {
        switch tool {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .kimiCode: return "Kimi Code"
        case .glmCoding: return "GLM Coding Plan"
        case .arkCoding: return "Ark Coding Plan"
        case .arkAgent: return "Ark Agent Plan"
        case .miniMax: return "MiniMax Token Plan"
        case .deepSeek: return "DeepSeek"
        case .openRouter: return "OpenRouter"
        case .openCode: return "OpenCode"
        case .grok: return "xAI API"
        case .copilot: return "GitHub Copilot"
        case .windsurf: return "Windsurf"
        case .jetBrainsAI: return "JetBrains AI"
        case .zed: return "Zed"
        case .antigravity: return "Antigravity"
        case .gemini: return "Gemini"
        }
    }
}
