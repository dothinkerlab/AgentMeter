import SwiftUI
import AppKit
import AgentMeterCore

/// 菜单栏弹出面板。视觉按 Claude Design 交付的「方向 C · 极简统一列表」实现:
/// 品牌色左轨 + 细行进度,弹窗高度最小、最贴菜单栏轻量气质。沿用 iOS 设计语言
/// (Codex 墨绿 / Claude 陶土橙)。并按交付的异常状态规范处理:加载骨架、未登录空态、
/// 登录失效(数据陈旧)、接近上限 / 额度耗尽的语义配色。
struct MenuBarContentView: View {
    @ObservedObject var model: AppModel
    @State private var expandedLocalDataSource: LocalDataSource?
    @State private var isShowingHealthIssues = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.menuSeparator)
            ScrollView(.vertical) {
                VStack(spacing: 8) {
                    content
                    ServiceAccountRows()
                }.frame(maxWidth: .infinity)
            }
            .frame(maxHeight: 560)
            Divider().overlay(Color.menuSeparator)
            footer
        }
        .frame(width: 320)
        .onChange(of: model.activeHealthIssues.isEmpty) { isEmpty in
            if isEmpty { isShowingHealthIssues = false }
        }
    }

    // MARK: - 页眉 / 页脚

    private var header: some View {
        let healthIssues = model.activeHealthIssues
        let healthTint = healthIssueTint(
            MacHealthIssueBuilder.highestSeverity(in: healthIssues) ?? .warning
        )
        return HStack(spacing: 8) {
            Text("AgentMeter")
                .font(.system(size: 16, weight: .heavy))
                .tracking(-0.4)
                .foregroundColor(Color.primary)

            // 同步状态胶囊:脉冲点 + 文案,反映真实的 lastCollectedAt(非伪造)。
            if let last = model.lastCollectedAt {
                syncPill(last: last)
            }

            Spacer(minLength: 6)

            if !healthIssues.isEmpty {
                Button {
                    isShowingHealthIssues.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(healthTint)
                            .frame(width: 6, height: 6)
                        Text(L10n.string("告警"))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(healthTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(healthTint.opacity(0.1)))
                }
                .buttonStyle(.borderless)
                .help(L10n.string("查看当前告警"))
                .accessibilityLabel(L10n.string("查看当前告警"))
                .popover(isPresented: $isShowingHealthIssues, arrowEdge: .top) {
                    healthIssuePopover(issues: model.activeHealthIssues)
                }
            }

            Button { Task { await model.collectNow(manualRefresh: true) } } label: {
                ZStack {
                    Circle().fill(Color.menuMutedFill).frame(width: 24, height: 24)
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Color.secondary)
                }
            }
            .buttonStyle(.borderless)
            .disabled(model.isCollecting)
            .help(L10n.string("立即刷新"))
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 11)
    }

    private func healthIssuePopover(issues: [MacHealthIssue]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.string("当前告警"))
                .font(.system(size: 13, weight: .semibold))
                .padding(.bottom, 8)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(issues.enumerated()), id: \.element.id) { index, issue in
                        if index > 0 {
                            Divider().padding(.vertical, 8)
                        }
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: issue.kind == .cloudKit
                                  ? "icloud.slash.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(healthIssueTint(issue.severity))
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.item.healthDisplayName)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(healthIssueMessage(issue))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 360)
        }
        .padding(12)
        .frame(width: 280)
    }

    private func healthIssueMessage(_ issue: MacHealthIssue) -> String {
        switch issue.kind {
        case .cloudKit:
            return L10n.string("CloudKit 同步失败，数据可能无法显示在其他设备。")
        case .resetCredits:
            return L10n.format("可用重置额度：%@", collectionFailureMessage(issue.reason))
        case .collection:
            return collectionFailureMessage(issue.reason)
        }
    }

    private func healthIssueTint(_ severity: MacHealthIssue.Severity) -> Color {
        severity == .error ? Color.menuStatusDanger : Color.menuStatusWarning
    }

    private func collectionFailureMessage(_ reason: QuotaStaleReason?) -> String {
        switch reason {
        case .credentialReadFailed: return L10n.string("无法读取本机凭据。")
        case .authExpired: return L10n.string("登录或凭据已失效。")
        case .networkFailure: return L10n.string("网络刷新失败。")
        case .endpointFailure: return L10n.string("服务暂时不可用。")
        case .responseChanged: return L10n.string("接口返回发生变化。")
        case .unknownFailure, nil: return L10n.string("刷新失败。")
        }
    }

    @ViewBuilder
    private func syncPill(last: Date) -> some View {
        let fresh = Date().timeIntervalSince(last) <= AppModel.staleThreshold
        let tint = fresh ? Color.menuStatusSuccess : Color.menuStatusWarning
        HStack(spacing: 4) {
            PulseDot(color: tint, animating: fresh && !model.isCollecting)
            Text(model.isCollecting ? L10n.string("更新中…") : freshnessText(last))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Color.secondary)
        }
        .padding(.leading, 6)
        .padding(.trailing, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(tint.opacity(0.1)))
    }

    private func freshnessText(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return L10n.string("刚刚更新") }
        return relativeAge(date)
    }

    private var footer: some View {
        HStack {
            Group {
                if #available(macOS 14.0, *) {
                    SettingsLink {
                        settingsFooterLabel
                    }
                } else {
                    Button {
                        expandedLocalDataSource = nil
                        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                        NSApp.activate(ignoringOtherApps: true)
                    } label: {
                        settingsFooterLabel
                    }
                }
            }
            .buttonStyle(.borderless)

            Spacer()

            Button { NSApplication.shared.terminate(nil) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                    Text(L10n.string("退出"))
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundColor(Color.menuStatusDanger)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var settingsFooterLabel: some View {
        HStack(spacing: 5) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 12, weight: .semibold))
            Text(L10n.string("设置"))
                .font(.system(size: 12.5, weight: .semibold))
        }
        .foregroundColor(Color.primary)
    }

    // MARK: - 主体(正常 / 加载 / 空态)

    @ViewBuilder
    private var content: some View {
        let items = model.orderedVisibleDisplayItems()
        if items.isEmpty {
            if model.lastCollectedAt == nil {
                LoadingView()
            } else if model.hidesInactiveTools && model.hasMainVisibleSnapshotsBeforeInactiveFilter {
                inactiveHiddenState
            } else if model.hasMainVisibilityFilteredSnapshots {
                manuallyHiddenState
            } else {
                emptyState
            }
        } else {
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element) { index, item in
                    if index > 0 {
                        localBillingDivider
                    }
                    displayRow(for: item)
                }
            }
        }
    }

    @ViewBuilder
    private func displayRow(for item: MacDisplayItemID) -> some View {
        switch item {
        case .codex, .claudeCode, .cursor, .kimiCode, .glmCoding, .miniMax, .arkCoding, .arkAgent,
             .copilot, .windsurf, .jetBrainsAI, .zed, .gemini:
            if let snapshot = model.snapshot(for: item) {
                ToolRow(
                    name: displayName(for: snapshot.tool),
                    plan: displayPlan(snapshot),
                    brand: brand(for: snapshot.tool),
                    tool: snapshot.tool,
                    isStale: model.isStale(snapshot),
                    staleLabel: (snapshot.tool == .arkCoding && !model.arkPlanController.isEnabled(.coding)) || (snapshot.tool == .arkAgent && !model.arkPlanController.isEnabled(.agent)) ? L10n.string("已暂停") : staleLabel(snapshot),
                    ageText: relativeAge(snapshot.updatedAt),
                    warning: planWarning(snapshot),
                    windows: orderedWindows(snapshot.windows),
                    resetSummary: resetSummary(snapshot.windows),
                    resetCredits: snapshot.resetCredits,
                    labelFor: shortLabel
                )
            }
        case .openAIAPI:
            if let usage = model.openAIAPIUsage {
                APICostUsageRow(
                    name: "OpenAI API", monogram: "OA", color: Color.menuBrandCodex,
                    usage: usage, isStale: apiCostIsStale(usage),
                    staleLabel: apiCostStaleLabel(usage), ageText: relativeAge(usage.updatedAt),
                    warning: apiCostWarning(usage, provider: "OpenAI")
                )
            }
        case .anthropicAPI:
            if let usage = model.anthropicAPIUsage {
                APICostUsageRow(
                    name: "Anthropic API", monogram: "A", color: Color.menuBrandClaude,
                    usage: usage, isStale: apiCostIsStale(usage),
                    staleLabel: apiCostStaleLabel(usage), ageText: relativeAge(usage.updatedAt),
                    warning: apiCostWarning(usage, provider: "Anthropic")
                )
            }
        case .perplexity:
            if let usage = model.perplexityUsage {
                MacPerplexityUsageRow(snapshot: .init(usage, paused: !model.perplexityController.enabled))
            }
        case .antigravity:
            let controller = model.antigravityController
            MacAntigravityQuotaRow(quota: controller.quota, failure: controller.failure,
                                  checking: controller.checking, ageText: controller.quota.map { relativeAge($0.updatedAt) })
        case .typesafe:
            if let usage = model.typesafeUsage { MacTypeSafeUsageRow(usage: usage) }
        case .kimiAPI:
            if let balance = model.kimiAPIBalance { MacKimiAPIBalanceRow(balance: balance) }
        case .deepSeek:
            if let balance = model.deepSeekBalance {
                DeepSeekBalanceRow(
                    balance: balance,
                    isStale: deepSeekIsStale(balance),
                    staleLabel: deepSeekStaleLabel(balance),
                    ageText: relativeAge(balance.updatedAt),
                    warning: deepSeekWarning(balance)
                )
            }
        case .openRouter:
            if let usage = model.openRouterUsage {
                OpenRouterUsageRow(
                    usage: usage,
                    isStale: openRouterIsStale(usage),
                    staleLabel: openRouterStaleLabel(usage),
                    ageText: relativeAge(usage.updatedAt),
                    warning: openRouterWarning(usage)
                )
            }
        case .xAI:
            if let usage = model.grokAPIUsage {
                GrokAPIUsageRow(
                    usage: usage,
                    isStale: grokIsStale(usage),
                    staleLabel: grokStaleLabel(usage),
                    ageText: relativeAge(usage.updatedAt),
                    warning: grokWarning(usage)
                )
            }
        case .cursorTeam:
            if let usage = model.cursorTeamUsage {
                CursorTeamUsageRow(
                    usage: usage,
                    isStale: usage.confidence != .fresh,
                    ageText: relativeAge(usage.updatedAt)
                )
            }
        }
    }

    private func expansionBinding(for source: LocalDataSource) -> Binding<Bool> {
        Binding(
            get: { expandedLocalDataSource == source },
            set: { expandedLocalDataSource = $0 ? source : nil }
        )
    }

    private var localBillingDivider: some View {
        Rectangle()
            .fill(Color.menuSeparator)
            .frame(height: 0.5)
            .padding(.leading, 19)
    }

    // MARK: - 本地旁路状态

    private func apiCostIsStale(_ usage: APICostUsage) -> Bool {
        usage.confidence != .fresh
            || Date().timeIntervalSince(usage.updatedAt) > AppModel.staleThreshold
    }

    private func apiCostStaleLabel(_ usage: APICostUsage) -> String {
        switch usage.confidence {
        case .fresh: return ""
        case .stale:
            switch usage.staleReason {
            case .authExpired: return L10n.string("需重新输入 key")
            case .networkFailure: return L10n.string("网络失败")
            case .endpointFailure: return L10n.string("服务暂不可用")
            case .responseChanged: return L10n.string("接口变化")
            default: return L10n.string("数据陈旧")
            }
        case .unknown:
            return usage.staleReason == .credentialReadFailed
                ? L10n.string("无法读取 key") : L10n.string("未取到数据")
        }
    }

    private func apiCostWarning(_ usage: APICostUsage, provider: String) -> String? {
        guard apiCostIsStale(usage) else { return nil }
        switch usage.confidence {
        case .fresh: return L10n.string("数据已超过刷新阈值,可能不是最新。")
        case .stale:
            switch usage.staleReason {
            case .authExpired: return L10n.format("%@ Admin API key 无效，请在设置里重新输入。", provider)
            case .networkFailure: return L10n.string("刷新遇到网络问题,已保留旧数据。")
            case .endpointFailure: return L10n.format("%@ 成本接口暂时不可用，已保留旧数据。", provider)
            case .responseChanged: return L10n.string("账单接口返回发生变化,暂时无法解析最新数据。")
            default: return L10n.string("数据陈旧,已保留旧数据。")
            }
        case .unknown:
            return L10n.format("从未成功取到 %@ API 账单，请确认 Admin API key 与组织权限。", provider)
        }
    }

    private func openRouterIsStale(_ usage: OpenRouterUsage) -> Bool {
        usage.confidence != .fresh
            || Date().timeIntervalSince(usage.updatedAt) > AppModel.staleThreshold
    }

    private func openRouterStaleLabel(_ usage: OpenRouterUsage) -> String {
        switch usage.confidence {
        case .fresh: return ""
        case .stale:
            switch usage.staleReason {
            case .authExpired: return L10n.string("需重新输入 key")
            case .networkFailure: return L10n.string("网络失败")
            case .endpointFailure: return L10n.string("服务暂不可用")
            case .responseChanged: return L10n.string("接口变化")
            default: return L10n.string("数据陈旧")
            }
        case .unknown:
            return usage.staleReason == .credentialReadFailed
                ? L10n.string("无法读取 key") : L10n.string("未取到数据")
        }
    }

    private func openRouterWarning(_ usage: OpenRouterUsage) -> String? {
        guard openRouterIsStale(usage) else { return nil }
        switch usage.confidence {
        case .fresh:
            return L10n.string("数据已超过刷新阈值,可能不是最新。")
        case .stale:
            switch usage.staleReason {
            case .authExpired:
                return L10n.string("OpenRouter API key 可能已失效,请在设置里重新输入。")
            case .networkFailure:
                return L10n.string("刷新遇到网络问题,已保留旧数据。")
            case .endpointFailure:
                return L10n.string("OpenRouter 用量接口暂时不可用,已保留旧数据。")
            case .responseChanged:
                return L10n.string("用量接口返回发生变化,暂时无法解析最新数据。")
            default:
                return L10n.string("数据陈旧,已保留旧数据。")
            }
        case .unknown:
            return usage.staleReason == .credentialReadFailed
                ? L10n.string("无法读取本机存的 OpenRouter API key,请在设置里重新输入。")
                : L10n.string("从未成功取到数据,请确认 API key 有效。")
        }
    }

    private func grokIsStale(_ usage: GrokAPIUsage) -> Bool {
        usage.confidence != .fresh
            || Date().timeIntervalSince(usage.updatedAt) > AppModel.staleThreshold
    }

    private func grokStaleLabel(_ usage: GrokAPIUsage) -> String {
        switch usage.confidence {
        case .fresh: return ""
        case .stale:
            switch usage.staleReason {
            case .authExpired: return L10n.string("需重新输入 key")
            case .networkFailure: return L10n.string("网络失败")
            case .endpointFailure: return L10n.string("服务暂不可用")
            case .responseChanged: return L10n.string("接口变化")
            default: return L10n.string("数据陈旧")
            }
        case .unknown:
            return usage.staleReason == .credentialReadFailed
                ? L10n.string("无法读取 key") : L10n.string("未取到数据")
        }
    }

    private func grokWarning(_ usage: GrokAPIUsage) -> String? {
        guard grokIsStale(usage) else { return nil }
        switch usage.confidence {
        case .fresh:
            return L10n.string("数据已超过刷新阈值,可能不是最新。")
        case .stale:
            switch usage.staleReason {
            case .authExpired:
                return L10n.string("xAI Management Key 或 Team ID 无效,请在设置里检查。")
            case .networkFailure:
                return L10n.string("刷新遇到网络问题,已保留旧数据。")
            case .endpointFailure:
                return L10n.string("xAI 账单接口暂时不可用,已保留旧数据。")
            case .responseChanged:
                return L10n.string("账单接口返回发生变化,暂时无法解析最新数据。")
            default:
                return L10n.string("数据陈旧,已保留旧数据。")
            }
        case .unknown:
            return usage.staleReason == .credentialReadFailed
                ? L10n.string("无法读取本机存的 xAI Management 凭据,请在设置里重新输入。")
                : L10n.string("从未成功取到 xAI API 账单,请确认 Management Key、Team ID 与权限。")
        }
    }

    private func deepSeekIsStale(_ balance: DeepSeekBalance) -> Bool {
        balance.confidence != .fresh
            || Date().timeIntervalSince(balance.updatedAt) > AppModel.staleThreshold
    }

    private func deepSeekStaleLabel(_ balance: DeepSeekBalance) -> String {
        switch balance.confidence {
        case .fresh: return ""
        case .stale:
            switch balance.staleReason {
            case .authExpired: return L10n.string("需重新输入 key")
            case .networkFailure: return L10n.string("网络失败")
            case .endpointFailure: return L10n.string("服务暂不可用")
            case .responseChanged: return L10n.string("接口变化")
            default: return L10n.string("数据陈旧")
            }
        case .unknown:
            return balance.staleReason == .credentialReadFailed
                ? L10n.string("无法读取 key")
                : L10n.string("未取到数据")
        }
    }

    private func deepSeekWarning(_ balance: DeepSeekBalance) -> String? {
        guard deepSeekIsStale(balance) else { return nil }
        switch balance.confidence {
        case .fresh:
            return L10n.string("数据已超过刷新阈值,可能不是最新。")
        case .stale:
            switch balance.staleReason {
            case .authExpired:
                return L10n.string("DeepSeek API key 可能已失效,请在设置里重新输入。")
            case .networkFailure:
                return L10n.string("刷新遇到网络问题,已保留旧数据。")
            case .endpointFailure:
                return L10n.string("DeepSeek 余额接口暂时不可用,已保留旧数据。")
            case .responseChanged:
                return L10n.string("余额接口返回发生变化,暂时无法解析最新数据。")
            default:
                return L10n.string("数据陈旧,已保留旧数据。")
            }
        case .unknown:
            if balance.staleReason == .credentialReadFailed {
                return L10n.string("无法读取本机存的 DeepSeek API key,请在设置里重新输入。")
            }
            return L10n.string("从未成功取到数据,请确认 API key 有效。")
        }
    }

    private var inactiveHiddenState: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(Color.menuMutedFill).frame(width: 46, height: 46)
                Image(systemName: "eye.slash")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundColor(Color.secondary)
            }
            .padding(.bottom, 14)

            Text(L10n.string("暂无近期数据"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Color.primary)
            Text(L10n.string("超过 48 小时未更新的服务已隐藏。可在设置里关闭。"))
                .font(.system(size: 12))
                .foregroundColor(Color.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(1.5)
                .padding(.top, 5)
                .padding(.horizontal, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 22)
        .padding(.vertical, 28)
    }

    private var manuallyHiddenState: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(Color.menuMutedFill).frame(width: 46, height: 46)
                Image(systemName: "eye.slash")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundColor(Color.secondary)
            }
            .padding(.bottom, 14)

            Text(L10n.string("主界面未显示服务"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Color.primary)
            Text(L10n.string("可在“通用 → 主界面服务与顺序”中重新开启展示。"))
                .font(.system(size: 12))
                .foregroundColor(Color.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(1.5)
                .padding(.top, 5)
                .padding(.horizontal, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 22)
        .padding(.vertical, 28)
    }

    /// 未登录 / 空状态(规范第 5 种)。无 in-app 登录入口——登录在 Claude Code / Codex CLI 里做,
    /// 这里只给引导文字,不放无动作的假按钮。
    private var emptyState: some View {
        VStack(spacing: 0) {
            ZStack {
                Circle().fill(Color.menuMutedFill).frame(width: 46, height: 46)
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundColor(Color.secondary)
            }
            .padding(.bottom, 14)

            Text(L10n.string("未连接任何账户"))
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundColor(Color.primary)
            Text(L10n.string("在 Claude Code / Codex 登录后即可追踪用量,且本机需登录同一 iCloud 账号。"))
                .font(.system(size: 12))
                .foregroundColor(Color.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(1.5)
                .padding(.top, 5)
                .padding(.horizontal, 6)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 22)
        .padding(.vertical, 28)
    }

    // MARK: - 窗口排序 / 文案

    private func orderedWindows(_ windows: [QuotaWindow]) -> [QuotaWindow] {
        if windows.allSatisfy({ $0.kind == .modelBucket }) {
            return windows
        }
        return windows.sorted { rank($0.kind) < rank($1.kind) }
    }

    private func rank(_ kind: WindowKind) -> Int {
        switch kind {
        case .fiveHour: return 0
        case .sevenDay: return 2
        case .sevenDayOpus: return 3
        case .sevenDaySonnet: return 4
        case .monthly: return 5
        case .daily: return 1
        case .weekly: return 1
        case .premiumInteractions: return 0
        case .chat: return 1
        case .editPredictions: return 0
        case .messages: return 0
        case .flowActions: return 1
        case .antigravityBucket, .modelBucket: return 0
        }
    }

    /// 行底部合并的重置说明:「5 小时 4h59m · 每周 2d0h 后重置」。全部已重置则「均已重置」。
    private func resetSummary(_ windows: [QuotaWindow]) -> String {
        let ordered = orderedWindows(windows).filter { $0.kind != .modelBucket }
        let future = ordered.compactMap { window -> (WindowKind, Date)? in
            guard let reset = window.resetsAt, reset.timeIntervalSinceNow > 0 else { return nil }
            return (window.kind, reset)
        }
        if future.isEmpty { return "" }
        let parts = future.map { "\(shortLabel($0.0)) \(shortDuration($0.1))" }
        return L10n.format("%@ 后重置", parts.joined(separator: " · "))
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

    private func displayPlan(_ snapshot: QuotaSnapshot) -> String? {
        guard snapshot.tool.supportsDeviceScopedSnapshots else { return snapshot.plan }
        return [snapshot.plan, "Mac"].compactMap { $0 }.joined(separator: " · ")
    }

    private func shortLabel(_ kind: WindowKind) -> String {
        QuotaWindowLabel.string(for: kind, style: .compactAbbrev)
    }

    private func staleLabel(_ snapshot: QuotaSnapshot) -> String {
        guard model.isStale(snapshot) else { return "" }
        switch snapshot.staleReason {
        case .authExpired, .credentialReadFailed:
            return L10n.string("需重新登录")
        case .networkFailure:
            return L10n.string("刷新失败")
        case .endpointFailure:
            return L10n.string("服务暂不可用")
        case .responseChanged:
            return L10n.string("接口变化")
        case .unknownFailure, nil:
            return L10n.string("数据陈旧")
        }
    }

    private func planWarning(_ snapshot: QuotaSnapshot) -> String? {
        let status: MacPlanQueryStatus
        switch snapshot.tool {
        case .miniMax: status = model.miniMaxStatus
        case .arkCoding:
            guard model.arkPlanController.isEnabled(.coding) else { return nil }
            status = model.arkPlanController.status(.coding)
        case .arkAgent:
            guard model.arkPlanController.isEnabled(.agent) else { return nil }
            status = model.arkPlanController.status(.agent)
        default: return staleWarning(snapshot)
        }
        if let message = status.message {
            if let retryAt = status.retryAt, retryAt > Date() {
                return message + " " + L10n.format("可于 %@ 后重试", retryAt.formatted(date: .omitted, time: .standard))
            }
            return message
        }
        return staleWarning(snapshot)
    }

    private func staleWarning(_ snapshot: QuotaSnapshot) -> String? {
        guard model.isStale(snapshot) else { return nil }
        switch snapshot.staleReason {
        case .authExpired:
            if snapshot.tool == .gemini {
                if snapshot.source == GeminiWebAdapter.source {
                    return L10n.string("Gemini 网页会话已过期。请在 Chrome 重新登录 gemini.google.com/usage 或更新手动 Cookie。")
                }
                return L10n.string("Gemini CLI 登录令牌已失效。请在终端运行 gemini 刷新登录后重试。")
            }
            return L10n.format("登录状态可能已失效。请在 %@ 重新登录。", displayName(for: snapshot.tool))
        case .credentialReadFailed:
            return L10n.format("无法读取本机登录凭据。请确认 %@ 已登录并允许 AgentMeter 读取。", displayName(for: snapshot.tool))
        case .networkFailure:
            return L10n.string("上次刷新遇到网络问题,已保留旧数据。可稍后再刷新。")
        case .endpointFailure:
            return L10n.string("用量服务暂时不可用,已保留旧数据。可稍后再试。")
        case .responseChanged:
            return L10n.string("用量接口返回发生变化,暂时无法解析最新数据。")
        case .unknownFailure:
            return L10n.string("上次刷新失败,已保留旧数据。")
        case nil:
            if snapshot.confidence == .unknown {
                return L10n.format("从未成功取到数据。检查是否已登录 %@。", displayName(for: snapshot.tool))
            }
            return L10n.string("数据已超过刷新阈值,可能不是最新。")
        }
    }

    private func relativeAge(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: Date())
    }

    private func shortDuration(_ date: Date) -> String {
        QuotaDurationFormat.short(until: date)
    }
}

// MARK: - 工具行(方向 C)
// MARK: - 工具行(方向 C)

struct ToolRow: View {
    let name: String
    let plan: String?
    let brand: Brand
    let tool: ToolKind
    let isStale: Bool
    let staleLabel: String
    let ageText: String
    let warning: String?
    let windows: [QuotaWindow]
    let resetSummary: String
    let resetCredits: RateLimitResetCredits?
    let labelFor: (WindowKind) -> String

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
                .fill(railColor)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 0) {
                headerLine
                if tool == .arkCoding || tool == .arkAgent || tool == .miniMax {
                    Text(ageText).font(.system(size: 10)).foregroundColor(Color.menuTertiaryText)
                        .padding(.top, 3)
                }

                if let warning {
                    warningBox(warning)
                        .padding(.top, 11)
                }

                VStack(spacing: 7) {
                    ForEach(windows, id: \.displayIdentifier) { w in
                        if w.kind == .modelBucket || w.modelBucket != nil {
                            ModelBucketLine(
                                label: w.modelBucket?.label ?? labelFor(w.kind),
                                remaining: w.remainingPercent,
                                resetsAt: w.resetsAt,
                                brand: brand
                            )
                        } else {
                            VStack(alignment: .leading, spacing: 3) {
                                WindowLine(label: labelFor(w.kind), remaining: w.remainingPercent, brand: brand)
                                if tool == .arkCoding || tool == .arkAgent || tool == .miniMax {
                                    Text(w.resetsAt.map { L10n.format("重置时间：%@", $0.formatted(date: .abbreviated, time: .standard)) }
                                         ?? L10n.string("重置时间未知"))
                                        .font(.system(size: 10)).foregroundColor(Color.menuTertiaryText)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 11)

                if !resetSummary.isEmpty {
                    Text(resetSummary)
                        .font(.system(size: 10.5))
                        .foregroundColor(Color.menuTertiaryText)
                        .padding(.top, 8)
                }

                if let resetCredits,
                   resetCredits.confidence != .unknown,
                   let count = resetCredits.availableCount,
                   count > 0 {
                    MacResetCreditsSummary(resetCredits: resetCredits)
                        .padding(.top, 10)
                }
            }
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 行左轨颜色反映该工具最紧的状态:陈旧→琥珀,有窗口耗尽→红,接近上限→琥珀,否则品牌色。
    private var railColor: Color {
        if isStale { return Color.menuStatusWarning }
        if windows.contains(where: { $0.remainingPercent <= 0 }) { return Color.menuStatusDanger }
        if windows.contains(where: { $0.remainingPercent <= 10 }) { return Color.menuStatusWarning }
        return brand.accent
    }

    private var headerLine: some View {
        HStack(spacing: 9) {
            BrandMark(tool: tool, brand: brand)

            Text(name)
                .font(.system(size: 14, weight: .bold))
                .tracking(-0.3)
                .foregroundColor(Color.primary)

            if let plan, !plan.isEmpty {
                Text(plan)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(brand.accent)
            }

            Spacer(minLength: 6)

            if isStale {
                Text(staleLabel)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Color.menuStatusWarning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.menuStatusWarning.opacity(0.12)))
            } else {
                Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                Text(ageText)
                    .font(.system(size: 11))
                    .foregroundColor(Color.menuTertiaryText)
            }
        }
    }

    private func warningBox(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color.menuStatusWarning)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(Color.menuStatusWarning)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.menuStatusWarning.opacity(0.12)))
    }
}

private struct MacResetCreditsSummary: View {
    let resetCredits: RateLimitResetCredits

    private var isStale: Bool {
        resetCredits.confidence != .fresh
            || Date().timeIntervalSince(resetCredits.updatedAt) > AppModel.staleThreshold
    }

    private var isExpiringSoon: Bool {
        guard let expiration = resetCredits.nearestExpiration else { return false }
        return expiration.timeIntervalSinceNow <= CodexResetCreditExpiryAlertPlanner.leadTime
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.counterclockwise.circle")
                .font(.system(size: 11, weight: .semibold))
            Text(summary)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundColor((isStale || isExpiringSoon) ? Color.menuStatusWarning : Color.menuStatusSuccess)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill((isStale || isExpiringSoon) ? Color.menuStatusWarning.opacity(0.12) : Color.menuStatusSuccess.opacity(0.10))
        )
    }

    private var summary: String {
        let count = resetCredits.availableCount ?? 0
        var parts = [L10n.format("可用重置 %d 次", count)]
        if resetCredits.hasIncompleteExpirationDetails {
            parts.append(L10n.string("部分到期时间未知"))
        } else if let expiration = resetCredits.nearestExpiration {
            parts.append(L10n.format("最近 %@ 到期", expiration.formatted(.dateTime.month().day())))
        }
        if isStale { parts.append(L10n.string("数据陈旧")) }
        return parts.joined(separator: " · ")
    }
}

private struct WindowLineAppearance {
    let remaining: Double
    let brand: Brand

    private var severity: Int {
        if remaining <= 0 { return 2 }       // 耗尽
        if remaining <= 10 { return 1 }      // 接近上限
        return 0
    }

    var fill: Color {
        switch severity {
        case 2: return Color.menuStatusDanger
        case 1: return Color.menuStatusWarning
        default: return brand.accent
        }
    }

    var track: Color {
        switch severity {
        case 2: return Color.menuStatusDanger.opacity(0.16)
        case 1: return Color.menuStatusWarning.opacity(0.16)
        default: return brand.accent.opacity(0.14)
        }
    }

    var pctColor: Color {
        switch severity {
        case 2: return Color.menuStatusDanger
        case 1: return Color.menuStatusWarning
        default: return Color.primary
        }
    }
}

/// 一条细行进度:label(定宽) + 进度条 + 百分比(定宽)。按剩余量做语义配色。
private struct WindowLine: View {
    let label: String
    let remaining: Double   // 剩余 %, 0–100
    let brand: Brand

    private var appearance: WindowLineAppearance {
        WindowLineAppearance(remaining: remaining, brand: brand)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(Color.secondary)
                .frame(width: 44, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(appearance.track)
                    Capsule().fill(appearance.fill)
                        .frame(width: geo.size.width * max(0, min(1, remaining / 100)))
                }
            }
            .frame(height: 6)

            Text("\(Int(remaining.rounded()))%")
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundColor(appearance.pctColor)
                .frame(width: 32, alignment: .trailing)
        }
    }
}

private struct ModelBucketLine: View {
    let label: String
    let remaining: Double
    let resetsAt: Date?
    let brand: Brand

    private var appearance: WindowLineAppearance {
        WindowLineAppearance(remaining: remaining, brand: brand)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundColor(Color.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("\(Int(remaining.rounded()))%")
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundColor(appearance.pctColor)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(appearance.track)
                    Capsule().fill(appearance.fill)
                        .frame(width: geo.size.width * max(0, min(1, remaining / 100)))
                }
            }
            .frame(height: 6)

            Text(resetsAt.map { L10n.format("重置时间：%@", $0.formatted(date: .abbreviated, time: .shortened)) }
                 ?? L10n.string("重置时间未知"))
                .font(.system(size: 10))
                .foregroundColor(Color.menuTertiaryText)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 同步脉冲点

/// 标题旁的「实时同步」绿点。新鲜时柔和呼吸,陈旧/采集中则静止,带一圈淡光晕。
private struct PulseDot: View {
    let color: Color
    let animating: Bool
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 5, height: 5)
            .overlay(Circle().stroke(color.opacity(0.18), lineWidth: 2).frame(width: 9, height: 9))
            .opacity(animating && pulse ? 0.4 : 1)
            .onAppear {
                guard animating else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}

// MARK: - 加载骨架(规范第 1 种)

private struct LoadingView: View {
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 9) {
                bar(width: 22, height: 22, radius: 6)
                bar(width: 74, height: 11)
                Spacer()
            }
            bar(height: 6)
            bar(width: 200, height: 6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .opacity(pulse ? 0.45 : 0.9)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }

    private func bar(width: CGFloat? = nil, height: CGFloat, radius: CGFloat = 999) -> some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(Color.menuMutedFill)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}

// MARK: - 品牌图标 / 色板

private struct BrandMark: View {
    let tool: ToolKind
    let brand: Brand

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(brand.accent)
                .frame(width: 22, height: 22)
            mark
        }
    }

    @ViewBuilder
    private var mark: some View {
        switch tool {
        case .codex:
            Text(">_")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(Color.menuOnBrand)
        case .claudeCode:
            Sunburst()
                .stroke(Color.menuOnBrand, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: 12, height: 12)
        case .cursor:
            Text("C").font(.system(size: 11, weight: .black)).foregroundColor(Color.menuOnBrand)
        case .kimiCode:
            Text("K").font(.system(size: 11, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .glmCoding:
            Text("GLM").font(.system(size: 7.5, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .arkCoding, .arkAgent:
            Text("Ark").font(.system(size: 8, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .miniMax:
            Text("MM").font(.system(size: 9, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .openCode:
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color.menuOnBrand)
        case .deepSeek:
            Text("DS")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .tracking(-0.3)
                .foregroundColor(Color.menuOnBrand)
        case .openRouter:
            Text("OR")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .tracking(-0.4)
                .foregroundColor(Color.menuOnBrand)
        case .grok:
            Text("xAI")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .tracking(-0.6)
                .foregroundColor(Color.menuOnBrand)
        case .copilot:
            Text("GH").font(.system(size: 9, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .windsurf:
            Text("W").font(.system(size: 11, weight: .black)).foregroundColor(Color.menuOnBrand)
        case .jetBrainsAI:
            Text("JB").font(.system(size: 9, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .antigravity:
            Text("G").font(.system(size: 11, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .zed:
            Text("Z").font(.system(size: 11, weight: .bold)).foregroundColor(Color.menuOnBrand)
        case .gemini:
            Image(systemName: "sparkle")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(Color.menuOnBrand)
        }
    }
}

/// Claude 标记:过中心的四条线(八角星芒)。
private struct Sunburst: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        for deg in stride(from: 0.0, to: 180.0, by: 45.0) {
            let rad = deg * .pi / 180
            let dx = cos(rad) * r, dy = sin(rad) * r
            path.move(to: CGPoint(x: c.x - dx, y: c.y - dy))
            path.addLine(to: CGPoint(x: c.x + dx, y: c.y + dy))
        }
        return path
    }
}

/// 每个服务一个品牌色。Codex 墨绿、Claude 陶土橙。
struct Brand {
    let accent: Color
}

func brand(for tool: ToolKind) -> Brand {
    switch tool {
    case .codex:
        return Brand(accent: .menuBrandCodex)
    case .claudeCode:
        return Brand(accent: .menuBrandClaude)
    case .cursor:
        return Brand(accent: .menuBrandCursor)
    case .kimiCode:
        return Brand(accent: .menuBrandKimi)
    case .glmCoding, .arkCoding, .arkAgent:
        return Brand(accent: .menuBrandGLM)
    case .miniMax:
        return Brand(accent: .menuBrandMiniMax)
    case .copilot:
        return Brand(accent: Color(red: 0.24, green: 0.24, blue: 0.28))
    case .windsurf:
        return Brand(accent: Color(red: 0.10, green: 0.55, blue: 0.72))
    case .jetBrainsAI:
        return Brand(accent: Color(red: 0.64, green: 0.20, blue: 0.78))
    case .antigravity:
        return Brand(accent: Color(red: 0.26, green: 0.52, blue: 0.96))
    case .zed:
        return Brand(accent: Color(red: 0.28, green: 0.46, blue: 0.31))
    case .gemini:
        return Brand(accent: Color(red: 0.31, green: 0.42, blue: 0.95))
    case .openCode:
        return Brand(accent: .menuBrandOpenCode)
    case .deepSeek:
        return Brand(accent: .menuBrandDeepSeek)
    case .openRouter:
        return Brand(accent: .menuBrandOpenRouter)
    case .grok:
        return Brand(accent: .menuBrandGrok)
    }
}

private extension Color {
    static let menuBrandCodex = Color("BrandCodex")
    static let menuBrandClaude = Color("BrandClaude")
    static let menuBrandCursor = Color("BrandCursor")
    static let menuBrandKimi = Color("BrandKimi")
    static let menuBrandGLM = Color("BrandGLM")
    static let menuBrandMiniMax = Color("BrandMiniMax")
    static let menuBrandOpenCode = Color("BrandOpenCode")
    static let menuBrandDeepSeek = Color("BrandDeepSeek")
    static let menuBrandOpenRouter = Color("BrandOpenRouter")
    static let menuBrandGrok = Color("BrandGrok")

    static let menuStatusSuccess = Color("StatusSuccess")
    static let menuStatusWarning = Color("StatusWarning")
    static let menuStatusDanger = Color("StatusDanger")

    static let menuSeparator = Color(nsColor: .separatorColor)
    static let menuControlBackground = Color(nsColor: .controlBackgroundColor)
    static let menuMutedFill = Color(nsColor: .quaternaryLabelColor)
    static let menuTertiaryText = Color(nsColor: .tertiaryLabelColor)
    static let menuOnBrand = Color(nsColor: .windowBackgroundColor)
}

// MARK: - Cursor Team 用量行（仅本机）

private struct CursorTeamUsageRow: View {
    let usage: CursorTeamUsage
    let isStale: Bool
    let ageText: String

    private let color = Color.menuBrandCursor

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle().fill(isStale ? Color.menuStatusWarning : color).frame(width: 3).padding(.vertical, 4)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    Text("CT")
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.menuOnBrand)
                        .frame(width: 25, height: 25)
                        .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    Text(L10n.string("Cursor 团队用量")).font(.system(size: 14, weight: .bold)).tracking(-0.3)
                    Spacer(minLength: 6)
                    if isStale {
                        Text(L10n.string("数据陈旧")).font(.system(size: 11, weight: .bold))
                            .foregroundColor(Color.menuStatusWarning)
                    } else {
                        Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                        Text(ageText).font(.system(size: 11)).foregroundColor(Color.menuTertiaryText)
                    }
                }
                if usage.hasKnownUsage {
                    HStack(spacing: 18) {
                        if let included = usage.includedSpendCents {
                            metric(L10n.string("套餐内用量"), cents: included)
                        }
                        metric(L10n.string("额外付费"), cents: usage.onDemandSpendCents)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.string("成员")).font(.system(size: 10.5)).foregroundColor(Color.secondary)
                            Text("\(usage.totalMembers)").font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                        }
                    }
                } else {
                    Text("—").font(.system(size: 22, weight: .heavy, design: .rounded)).foregroundStyle(.secondary)
                }
            }
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metric(_ label: String, cents: Decimal) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10.5)).foregroundColor(Color.secondary)
            Text(dollars(cents / 100)).font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
        }
    }

    private func dollars(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "$—"
    }
}

// MARK: - 组织 API 成本行(本地旁路)

private struct APICostUsageRow: View {
    let name: String
    let monogram: String
    let color: Color
    let usage: APICostUsage
    let isStale: Bool
    let staleLabel: String
    let ageText: String
    let warning: String?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle().fill(isStale ? Color.menuStatusWarning : color).frame(width: 3).padding(.vertical, 4)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 9) {
                    Text(monogram)
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.menuOnBrand)
                        .frame(width: 25, height: 25)
                        .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    Text(name).font(.system(size: 14, weight: .bold)).tracking(-0.3)
                    Spacer(minLength: 6)
                    if isStale {
                        Text(staleLabel).font(.system(size: 11, weight: .bold))
                            .foregroundColor(Color.menuStatusWarning)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(Capsule().fill(Color.menuStatusWarning.opacity(0.12)))
                    } else {
                        Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                        Text(ageText).font(.system(size: 11)).foregroundColor(Color.menuTertiaryText)
                    }
                }
                if let warning {
                    HStack(spacing: 8) {
                        Image(systemName: "lock").font(.system(size: 12, weight: .semibold))
                        Text(warning).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundColor(Color.menuStatusWarning)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.menuStatusWarning.opacity(0.12)))
                }
                if usage.hasKnownUsage {
                    HStack(spacing: 18) {
                        metric("\(L10n.string("今日")) (UTC)", usage.usageDaily)
                        metric("\(L10n.string("本周")) (UTC)", usage.usageWeekly)
                        metric("\(L10n.string("本月")) (UTC)", usage.usageMonthly)
                    }
                } else {
                    Text("—").font(.system(size: 22, weight: .heavy, design: .rounded)).foregroundStyle(.secondary)
                }
            }
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metric(_ label: String, _ value: Decimal) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10.5)).foregroundColor(Color.secondary)
            Text(dollars(value)).font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
        }
    }

    private func dollars(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "$\(value)"
    }
}

// MARK: - OpenRouter 用量行(本地旁路)

private struct OpenRouterUsageRow: View {
    let usage: OpenRouterUsage
    let isStale: Bool
    let staleLabel: String
    let ageText: String
    let warning: String?

    private let brandColor = Color.menuBrandOpenRouter

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(isStale ? Color.menuStatusWarning : brandColor)
                .frame(width: 3)
                .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 10) {
                headerLine
                if let warning { warningBox(warning) }
                if usage.hasKnownUsage {
                    periodGrid
                    limitLine
                    detailLine
                } else {
                    Text("—")
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundColor(Color.secondary)
                }
            }
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var headerLine: some View {
        HStack(spacing: 9) {
            BrandMark(tool: .openRouter, brand: brand(for: .openRouter))
            Text("OpenRouter")
                .font(.system(size: 14, weight: .bold))
                .tracking(-0.3)
                .foregroundColor(Color.primary)
            if let label = usage.keyLabel, !label.isEmpty {
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                    .foregroundColor(brandColor)
            }
            Spacer(minLength: 6)
            if isStale {
                Text(staleLabel)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Color.menuStatusWarning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.menuStatusWarning.opacity(0.12)))
            } else {
                Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                Text(ageText).font(.system(size: 11)).foregroundColor(Color.menuTertiaryText)
            }
        }
    }

    private var periodGrid: some View {
        HStack(spacing: 18) {
            metric(L10n.string("今日"), usage.usageDaily)
            metric(L10n.string("本周"), usage.usageWeekly)
            metric(L10n.string("本月"), usage.usageMonthly)
        }
    }

    private func metric(_ label: String, _ value: Decimal) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10.5)).foregroundColor(Color.secondary)
            Text(dollars(value))
                .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundColor(Color.primary)
        }
    }

    @ViewBuilder
    private var limitLine: some View {
        if let limit = usage.limit {
            HStack(spacing: 5) {
                Text(L10n.string("限额剩余"))
                    .font(.system(size: 11)).foregroundColor(Color.secondary)
                Text(usage.limitRemaining.map(dollars) ?? "—")
                    .font(.system(size: 12, weight: .bold).monospacedDigit())
                    .foregroundColor(brandColor)
                Text("/ \(dollars(limit))")
                    .font(.system(size: 11)).foregroundColor(Color.secondary)
                if let reset = resetLabel(usage.limitReset) {
                    Text("· \(reset)")
                        .font(.system(size: 11)).foregroundColor(Color.secondary)
                }
            }
        } else {
            Text(L10n.string("未设置 key 限额"))
                .font(.system(size: 11)).foregroundColor(Color.secondary)
        }
    }

    private var detailLine: some View {
        HStack(spacing: 10) {
            Text("\(L10n.string("累计")) \(dollars(usage.usage))")
            if usage.hasBYOKUsage {
                Text("BYOK \(dollars(usage.byokUsage))")
            }
            if let expiresAt = usage.expiresAt {
                Text("\(L10n.string("到期")) \(expiresAt.formatted(date: .numeric, time: .omitted))")
            }
        }
        .font(.system(size: 10.5))
        .foregroundColor(Color.secondary)
    }

    private func dollars(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "$\(value)"
    }

    private func resetLabel(_ reset: String?) -> String? {
        switch reset {
        case "daily": return L10n.string("每日重置")
        case "weekly": return L10n.string("每周重置")
        case "monthly": return L10n.string("每月重置")
        case .some(let value): return value
        case nil: return nil
        }
    }

    private func warningBox(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color.menuStatusWarning)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(Color.menuStatusWarning)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.menuStatusWarning.opacity(0.12)))
    }
}

// MARK: - xAI API 账单行(本地旁路)

private struct GrokAPIUsageRow: View {
    let usage: GrokAPIUsage
    let isStale: Bool
    let staleLabel: String
    let ageText: String
    let warning: String?

    private let brandColor = Color.menuBrandGrok

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(isStale ? Color.menuStatusWarning : brandColor)
                .frame(width: 3)
                .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 10) {
                headerLine
                if let warning { warningBox(warning) }
                if usage.hasKnownUsage {
                    HStack(spacing: 18) {
                        metric(L10n.string("今日"), usage.usageDaily)
                        metric(L10n.string("本周"), usage.usageWeekly)
                        metric(L10n.string("本月"), usage.usageMonthly)
                    }
                    HStack(spacing: 12) {
                        detail(L10n.string("预付余额"), usage.prepaidBalance)
                        if usage.postpaidMonthlyLimit == 0 {
                            Text(L10n.string("后付已关闭"))
                        } else {
                            detail(L10n.string("月度后付限额"), usage.postpaidMonthlyLimit)
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundColor(Color.secondary)
                } else {
                    Text("—")
                        .font(.system(size: 22, weight: .heavy, design: .rounded))
                        .foregroundColor(Color.secondary)
                }
            }
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var headerLine: some View {
        HStack(spacing: 9) {
            BrandMark(tool: .grok, brand: brand(for: .grok))
            Text("xAI API")
                .font(.system(size: 14, weight: .bold))
                .tracking(-0.3)
                .foregroundColor(Color.primary)
            Spacer(minLength: 6)
            if isStale {
                Text(staleLabel)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Color.menuStatusWarning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.menuStatusWarning.opacity(0.12)))
            } else {
                Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                Text(ageText).font(.system(size: 11)).foregroundColor(Color.menuTertiaryText)
            }
        }
    }

    private func metric(_ label: String, _ value: Decimal) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 10.5)).foregroundColor(Color.secondary)
            Text(dollars(value))
                .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundColor(Color.primary)
        }
    }

    private func detail(_ label: String, _ value: Decimal) -> Text {
        Text("\(label) \(dollars(value))")
    }

    private func dollars(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "$\(value)"
    }

    private func warningBox(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color.menuStatusWarning)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(Color.menuStatusWarning)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.menuStatusWarning.opacity(0.12)))
    }
}

// MARK: - DeepSeek 余额行(旁路,不计入 CloudKit 系统)

/// DeepSeek 余额展示行。与 `ToolRow` 平级:左轨品牌色 + 标题行 + 总余额 + 赠金/充值拆分。
/// 不渲染进度条或重置时间 —— 余额是绝对值,没有「剩余%」和「重置」概念(架构铁律 3 的例外)。
private struct DeepSeekBalanceRow: View {
    let balance: DeepSeekBalance
    let isStale: Bool
    let staleLabel: String
    let ageText: String
    let warning: String?

    private let brandColor = Color.menuBrandDeepSeek

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // 左轨:陈旧→琥珀,无余额(`is_available == false`)→红,否则品牌蓝。
            Rectangle()
                .fill(railColor)
                .frame(width: 3)
                .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 10) {
                headerLine

                if let warning {
                    warningBox(warning)
                        .padding(.top, 2)
                }

                if balance.hasKnownBalance {
                    balanceGrid
                } else {
                    unknownBalancePlaceholder
                }

                if balance.shouldShowUnavailable {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color.menuStatusDanger)
                        Text(L10n.string("账户无可用余额"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color.menuStatusDanger)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var railColor: Color {
        if isStale { return Color.menuStatusWarning }
        if !balance.isAvailable { return Color.menuStatusDanger }
        return brandColor
    }

    private var headerLine: some View {
        HStack(spacing: 9) {
            BrandMark(tool: .deepSeek, brand: brand(for: .deepSeek))

            Text("DeepSeek")
                .font(.system(size: 14, weight: .bold))
                .tracking(-0.3)
                .foregroundColor(Color.primary)

            Text(L10n.string("余额"))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(brandColor)

            Spacer(minLength: 6)

            if isStale {
                Text(staleLabel)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Color.menuStatusWarning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.menuStatusWarning.opacity(0.12)))
            } else {
                Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                Text(ageText)
                    .font(.system(size: 11))
                    .foregroundColor(Color.menuTertiaryText)
            }
        }
    }

    /// 大号总余额 + 赠金/充值拆分两小行。币种符号按 currency 决定(CNY ¥ / USD $)。
    private var balanceGrid: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(currencySymbol)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(brandColor)
                Text(balance.totalBalance)
                    .font(.system(size: 22, weight: .heavy, design: .rounded).monospacedDigit())
                    .foregroundColor(Color.primary)
                Text(balance.currency)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color.menuTertiaryText)
                    .padding(.leading, 2)
            }

            HStack(spacing: 16) {
                splitLine(label: L10n.string("赠金"), value: balance.grantedBalance)
                splitLine(label: L10n.string("充值"), value: balance.toppedUpBalance)
            }
        }
    }

    private var unknownBalancePlaceholder: some View {
        Text("—")
            .font(.system(size: 22, weight: .heavy, design: .rounded))
            .foregroundColor(Color.secondary)
            .accessibilityLabel(L10n.string("未取到余额数据"))
    }

    private func splitLine(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(Color.secondary)
            Text("\(currencySymbol)\(value)")
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundColor(Color.primary)
        }
    }

    private var currencySymbol: String {
        switch balance.currency.uppercased() {
        case "CNY", "RMB": return "¥"
        case "USD": return "$"
        default: return ""
        }
    }

    private func warningBox(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color.menuStatusWarning)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(Color.menuStatusWarning)
                .lineSpacing(1.5)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.menuStatusWarning.opacity(0.12)))
    }
}

// MARK: - 本地旁路 API key 设置

private enum LocalDataSource {
    case openRouter
    case grok
    case deepSeek
}

private struct LocalDataSourceDisclosureLabel: View {
    let title: String
    let isConfigured: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(Color.primary)

            Spacer(minLength: 8)

            Text(L10n.string(isConfigured ? "已配置" : "未配置"))
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(isConfigured ? Color.menuStatusSuccess : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(isConfigured ? Color.menuStatusSuccess.opacity(0.1) : Color.menuMutedFill)
                )
        }
    }
}

private struct OpenRouterKeySettingsSection: View {
    @Binding var isExpanded: Bool
    let onSaved: () -> Void

    @State private var keyInput = ""
    @State private var hasExistingKey = false
    @State private var saveError: String?
    @State private var savedFlash = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                SecureField("sk-or-v1-...", text: $keyInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.menuControlBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.menuSeparator, lineWidth: 0.5))

                if let saveError {
                    Text(saveError).font(.system(size: 11)).foregroundColor(Color.menuStatusDanger)
                }

                HStack(spacing: 8) {
                    Button { save() } label: {
                        Text(savedFlash ? L10n.string("已保存") : L10n.string("保存"))
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasExistingKey {
                        Button(role: .destructive) { delete() } label: {
                            Text(L10n.string("删除"))
                                .font(.system(size: 12, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            LocalDataSourceDisclosureLabel(
                title: "OpenRouter",
                isConfigured: hasExistingKey
            )
        }
        .tint(Color.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onAppear { reload() }
    }

    private func reload() {
        do {
            let key = try OpenRouterKeyStore.read()
            hasExistingKey = key?.isEmpty == false
            keyInput = ""
            saveError = nil
        } catch {
            saveError = "\(error)"
        }
    }

    private func save() {
        let trimmed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try OpenRouterKeyStore.save(apiKey: trimmed)
            hasExistingKey = true
            keyInput = ""
            saveError = nil
            savedFlash = true
            onSaved()
            Task {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await MainActor.run { savedFlash = false }
            }
        } catch {
            saveError = "\(error)"
        }
    }

    private func delete() {
        do {
            try OpenRouterKeyStore.delete()
            hasExistingKey = false
            keyInput = ""
            saveError = nil
            onSaved()
        } catch {
            saveError = "\(error)"
        }
    }
}

// MARK: - Grok Management 凭据设置区

private struct GrokKeySettingsSection: View {
    @Binding var isExpanded: Bool
    let onSaved: () -> Void

    @State private var keyInput = ""
    @State private var teamIDInput = ""
    @State private var hasExistingCredentials = false
    @State private var saveError: String?
    @State private var savedFlash = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                SecureField("xai-...", text: $keyInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.menuControlBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.menuSeparator, lineWidth: 0.5))

                TextField(L10n.string("Team ID"), text: $teamIDInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.menuControlBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.menuSeparator, lineWidth: 0.5))

                if let saveError {
                    Text(saveError).font(.system(size: 11)).foregroundColor(Color.menuStatusDanger)
                }

                HStack(spacing: 8) {
                    Button { save() } label: {
                        Text(savedFlash ? L10n.string("已保存") : L10n.string("保存"))
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || teamIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if hasExistingCredentials {
                        Button(role: .destructive) { delete() } label: {
                            Text(L10n.string("删除"))
                                .font(.system(size: 12, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            LocalDataSourceDisclosureLabel(
                title: L10n.string("xAI API 账单"),
                isConfigured: hasExistingCredentials
            )
        }
        .tint(Color.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onAppear { reload() }
    }

    private func reload() {
        do {
            let credentials = try GrokManagementKeyStore.read()
            hasExistingCredentials = credentials != nil
            keyInput = ""
            teamIDInput = credentials?.teamID ?? ""
            saveError = nil
        } catch {
            saveError = "\(error)"
        }
    }

    private func save() {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let teamID = teamIDInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !teamID.isEmpty else { return }
        do {
            try GrokManagementKeyStore.save(credentials: .init(managementKey: key, teamID: teamID))
            hasExistingCredentials = true
            keyInput = ""
            saveError = nil
            savedFlash = true
            onSaved()
            Task {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await MainActor.run { savedFlash = false }
            }
        } catch {
            saveError = "\(error)"
        }
    }

    private func delete() {
        do {
            try GrokManagementKeyStore.delete()
            hasExistingCredentials = false
            keyInput = ""
            teamIDInput = ""
            saveError = nil
            onSaved()
        } catch {
            saveError = "\(error)"
        }
    }
}

// MARK: - DeepSeek API key 设置区

/// 设置面板里独立一栏:输入/更新/删除 DeepSeek API key。旁路工具没有 OAuth 登录态,
/// 用户需手动从 platform.deepseek.com 创建 key 后粘贴进来。保存后立即触发一次采集。
private struct DeepSeekKeySettingsSection: View {
    @Binding var isExpanded: Bool
    let onSaved: () -> Void

    @State private var keyInput: String = ""
    @State private var hasExistingKey: Bool = false
    @State private var saveError: String?
    @State private var savedFlash: Bool = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                SecureField("sk-...", text: $keyInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, design: .monospaced))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.menuControlBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.menuSeparator, lineWidth: 0.5))

                if let saveError {
                    Text(saveError)
                        .font(.system(size: 11))
                        .foregroundColor(Color.menuStatusDanger)
                }

                HStack(spacing: 8) {
                    Button {
                        save()
                    } label: {
                        Text(savedFlash ? L10n.string("已保存") : L10n.string("保存"))
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(keyInput.trimmingCharacters(in: .whitespaces).isEmpty)

                    if hasExistingKey {
                        Button(role: .destructive) {
                            delete()
                        } label: {
                            Text(L10n.string("删除"))
                                .font(.system(size: 12, weight: .semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            LocalDataSourceDisclosureLabel(
                title: "DeepSeek",
                isConfigured: hasExistingKey
            )
        }
        .tint(Color.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .onAppear { reload() }
    }

    private func reload() {
        do {
            let key = try DeepSeekKeyStore.read()
            hasExistingKey = (key?.isEmpty == false)
            if hasExistingKey { keyInput = "" }  // 不回填到框里,避免误显明文
        } catch {
            saveError = "\(error)"
        }
    }

    private func save() {
        let trimmed = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try DeepSeekKeyStore.save(apiKey: trimmed)
            hasExistingKey = true
            keyInput = ""
            saveError = nil
            savedFlash = true
            onSaved()
            Task {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                await MainActor.run { savedFlash = false }
            }
        } catch {
            saveError = "\(error)"
        }
    }

    private func delete() {
        do {
            try DeepSeekKeyStore.delete()
            hasExistingKey = false
            keyInput = ""
            onSaved()
        } catch {
            saveError = "\(error)"
        }
    }
}
