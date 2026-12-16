import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import UniformTypeIdentifiers
import AgentMeterCore

enum MacSettingsRoute: Hashable {
    case general
    case ark(ArkPlanAdapter.Product)
    case automatic(PlanProviderKind)
    case antigravity
    case manual(ManualProviderKind)
    case about
}

struct MacSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var selection: MacSettingsRoute?
    @State private var searchText = ""

    init(model: AppModel, initialSelection: MacSettingsRoute? = nil) {
        self.model = model
        let isProviderScreenshot = ProcessInfo.processInfo.arguments.contains(
            "--agentmeter-screenshot-provider-settings"
        )
        _selection = State(initialValue: initialSelection ?? (isProviderScreenshot ? .manual(.openRouter) : .general))
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label(L10n.string("通用"), systemImage: "gearshape")
                    .tag(MacSettingsRoute.general)

                Section("Plan") {
                    ForEach(filteredPlanProviders, id: \.self) { provider in
                        if provider == .arkCoding || provider == .arkAgent {
                            ProviderSidebarRow(name: provider.settingsDisplayName, mark: "Ark", tint: .blue,
                                state: model.arkPlanController.state(provider == .arkCoding ? .coding : .agent))
                                .tag(MacSettingsRoute.ark(provider == .arkCoding ? .coding : .agent))
                        } else if provider == .antigravity {
                            ProviderSidebarRow(
                                name: provider.settingsDisplayName,
                                mark: provider.settingsMonogram,
                                tint: provider.settingsTint,
                                state: model.antigravityController.state
                            )
                            .tag(MacSettingsRoute.antigravity)
                        } else if let manualProvider = provider.manualProvider {
                            ProviderSidebarRow(
                                name: provider.settingsDisplayName,
                                mark: provider.settingsMonogram,
                                tint: provider.settingsTint,
                                state: model.manualProviderState(manualProvider)
                            )
                            .tag(MacSettingsRoute.manual(manualProvider))
                        } else {
                            ProviderSidebarRow(
                                name: provider.settingsDisplayName,
                                mark: provider.settingsMonogram,
                                tint: provider.settingsTint,
                                state: model.automaticPlanProviderState(provider)
                            )
                            .tag(MacSettingsRoute.automatic(provider))
                        }
                    }
                }

                Section(L10n.string("API 余额与账单")) {
                    ForEach(filteredBillingProviders, id: \.self) { provider in
                        ProviderSidebarRow(
                            name: provider.settingsDisplayName,
                            mark: provider.settingsMonogram,
                            tint: provider.settingsTint,
                            state: model.manualProviderState(provider)
                        )
                        .tag(MacSettingsRoute.manual(provider))
                    }
                }

                Label(L10n.string("关于 AgentMeter"), systemImage: "info.circle")
                    .tag(MacSettingsRoute.about)
            }
            .navigationTitle(L10n.string("设置"))
            .searchable(text: $searchText, prompt: L10n.string("搜索服务商"))
            .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 760, minHeight: 520)
    }

    @ViewBuilder
    private var detail: some View {
        switch selection ?? .general {
        case .general:
            MacGeneralSettingsView(model: model)
        case let .automatic(provider):
            if provider == .gemini {
                MacGeminiSettingsView(model: model)
            } else {
                MacAutomaticProviderDetail(provider: provider, model: model)
            }
        case .antigravity:
            MacAntigravitySettingsView(model: model, controller: model.antigravityController)
        case let .manual(provider):
            if provider == .typesafe {
                MacTypeSafeSettingsView(controller: model.typeSafeController)
            } else if provider == .perplexity {
                MacPerplexitySettingsView(controller: model.perplexityController)
            } else {
                MacManualProviderDetail(provider: provider, model: model).id(provider)
            }
        case .ark(let product):
            MacArkPlanSettingsView(product: product, controller: model.arkPlanController).id(product)
        case .about:
            MacAboutSettingsView(model: model)
        }
    }

    private var filteredPlanProviders: [PlanProviderKind] {
        PlanProviderKind.allCases.filter { provider in
            searchText.isEmpty
                || provider.settingsDisplayName.localizedCaseInsensitiveContains(searchText)
                || (provider == .antigravity && "agy".localizedCaseInsensitiveContains(searchText))
        }
    }

    private var filteredBillingProviders: [ManualProviderKind] {
        ManualProviderKind.allCases.filter { $0.category == .billing }.filter { provider in
            provider.settingsDisplayName.localizedCaseInsensitiveContains(searchText) || searchText.isEmpty
        }
    }
}

private struct MacAntigravitySettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var controller: MacAntigravityController

    var body: some View {
        Form {
            Section {
                ProviderDetailHeader(name: MacDisplayItemID.antigravity.settingsDisplayName, mark: "G", tint: .blue,
                                     state: controller.state)
                Toggle(L10n.string("监控 Antigravity 额度"), isOn: Binding(get: { controller.enabled }, set: { enabled in
                    controller.setEnabled(enabled)
                    if enabled { Task { await model.refreshAntigravity(force: true) } }
                }))
            }
            Section(L10n.string("数据来源")) {
                Text(L10n.string("安装独立 Antigravity CLI（agy）并登录个人 Google 账号。开启监控会通过私有 iCloud 同步额度到同一 Apple ID 的 iPhone 和 Watch，关闭会清除云端额度。请只在一台 Mac 上开启。"))
                Link(L10n.string("安装 Antigravity CLI"), destination: URL(string: "https://antigravity.google/docs/cli/tutorial/")!)
                Link(L10n.string("从 Gemini CLI 迁移"), destination: URL(string: "https://github.com/google-gemini/gemini-cli/discussions/27274")!)
            }
            Section(L10n.string("额度恢复提醒（桌面版 App 与 CLI）")) {
                Toggle(L10n.string("5 小时重置提醒"), isOn: $model.fiveHourResetNotificationsEnabled)
                Text(L10n.string("开启后，当 Antigravity 任一模型组的 5 小时额度低于 10% 且周额度未耗尽时，在重置时间发送系统通知。桌面版 App 收到提醒后可手动继续原对话。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            AntigravityResumeMonitorView(coordinator: model.antigravityResumeCoordinator)
            AntigravityAppBridgeView(coordinator: model.antigravityAppResumeCoordinator)
            if let sync = controller.cloudSync {
                AntigravityCloudStatus(sync: sync)
            }
            if let failure = controller.failure {
                Section(L10n.string("下一步")) {
                    Text(failure.message)
                }
            }
            Section {
                Button {
                    Task { await model.refreshAntigravity(force: true) }
                } label: {
                    Label(L10n.string("重新检测"), systemImage: "arrow.clockwise")
                }
                .disabled(!controller.enabled || controller.checking)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(MacDisplayItemID.antigravity.settingsDisplayName)
    }
}

private struct AntigravityCloudStatus: View {
    @ObservedObject var sync: MacAntigravityCloudSync

    var body: some View {
        if sync.failed {
            Section {
                Label(L10n.string("暂时无法同步 Antigravity，将自动重试。请检查 iCloud 登录和网络。"),
                      systemImage: "exclamationmark.icloud")
            }
        }
    }
}

private struct MacGeneralSettingsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            ServiceAccountSettings(hasPro: false)
            Section(L10n.string("菜单栏")) {
                Toggle(L10n.string("菜单栏显示百分比"), isOn: $model.showsStatusPercentage)
                Toggle(L10n.string("隐藏 48 小时未更新服务"), isOn: $model.hidesInactiveTools)
            }

            Section(L10n.string("通知与启动")) {
                Toggle(L10n.string("5 小时重置提醒"), isOn: $model.fiveHourResetNotificationsEnabled)
                Toggle(
                    L10n.string("开机自启"),
                    isOn: Binding(
                        get: { model.loginItemEnabled },
                        set: { model.setLoginItem($0) }
                    )
                )
            }

            Section {
                ForEach(Array(model.displayOrder.enumerated()), id: \.element) { index, item in
                    HStack(spacing: 10) {
                        ProviderMark(mark: item.settingsMonogram, tint: item.settingsTint)
                        Text(item.settingsDisplayName)
                        Spacer()
                        Toggle(
                            L10n.string("在主界面显示"),
                            isOn: Binding(
                                get: { model.isDisplayItemVisible(item) },
                                set: { model.setDisplayItemVisible(item, visible: $0) }
                            )
                        )
                        .labelsHidden()
                        .help(L10n.string("在主界面显示"))

                        Button { move(index, -1) } label: { Image(systemName: "chevron.up") }
                            .buttonStyle(.borderless)
                            .disabled(index == 0)
                            .help(L10n.string("上移"))
                        Button { move(index, 1) } label: { Image(systemName: "chevron.down") }
                            .buttonStyle(.borderless)
                            .disabled(index == model.displayOrder.count - 1)
                            .help(L10n.string("下移"))
                    }
                    .padding(.vertical, 3)
                }
                .onMove { source, destination in
                    var order = model.displayOrder
                    order.move(fromOffsets: source, toOffset: destination)
                    model.setDisplayOrder(order)
                }
            } header: {
                Text(L10n.string("主界面服务与顺序"))
            } footer: {
                Text(L10n.string("这里只控制此 Mac 的展示，不会停止采集、同步或通知。"))
            }

            MacAppStoreDownloadSection()
        }
        .formStyle(.grouped)
        .navigationTitle(L10n.string("通用"))
    }

    private func move(_ index: Int, _ offset: Int) {
        let destination = index + offset
        guard model.displayOrder.indices.contains(index), model.displayOrder.indices.contains(destination) else { return }
        var order = model.displayOrder
        order.swapAt(index, destination)
        model.setDisplayOrder(order)
    }
}

private struct MacGeminiSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var cookieInput = ""
    @State private var inputError: String?
    @State private var confirmRemoval = false

    private var isEnabled: Bool { model.isExtendedProviderEnabled(.gemini) }

    var body: some View {
        Form {
            Section {
                ProviderDetailHeader(
                    name: "Gemini",
                    mark: "✦",
                    tint: Color(red: 0.31, green: 0.42, blue: 0.95),
                    state: model.automaticPlanProviderState(.gemini)
                )
                if isEnabled {
                    Button(L10n.string("暂停采集")) {
                        Task { _ = await model.setExtendedProviderEnabled(.gemini, enabled: false) }
                    }
                    .disabled(model.geminiChecking)
                } else {
                    Button(L10n.string("启用并检测")) {
                        Task { _ = await model.setExtendedProviderEnabled(.gemini, enabled: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.geminiChecking)
                }
            }

            Section(L10n.string("数据来源")) {
                Picker(L10n.string("来源"), selection: Binding(
                    get: { model.geminiUsageSource },
                    set: { value in
                        inputError = nil
                        cookieInput = ""
                        model.setGeminiUsageSource(value)
                        Task {
                            await model.loadGeminiSettings()
                            if model.isExtendedProviderEnabled(.gemini) {
                                await model.refreshGemini(allowInteraction: false)
                            }
                        }
                    }
                )) {
                    Text(L10n.string("Gemini App / 网页端")).tag(GeminiUsageSource.web)
                    Text("Gemini CLI").tag(GeminiUsageSource.cli)
                }

                if model.geminiUsageSource == .web {
                    Text(L10n.string("读取 gemini.google.com/usage 的 5 小时与每周额度（与 Gemini Mac App 共用），与 Google Antigravity 独立。开启后通过私有 iCloud 同步到同一 Apple ID 的 iPhone 和 Watch，暂停采集会清除云端记录。"))
                    Picker(L10n.string("凭据来源"), selection: Binding(
                        get: { model.geminiWebCookieSource },
                        set: { value in
                            inputError = nil
                            cookieInput = ""
                            model.setGeminiWebCookieSource(value)
                            Task {
                                await model.loadGeminiSettings()
                                if model.isExtendedProviderEnabled(.gemini) {
                                    await model.refreshGemini(allowInteraction: false)
                                }
                            }
                        }
                    )) {
                        Text(L10n.string("Chrome 自动读取")).tag(GeminiWebCookieSource.auto)
                        Text(L10n.string("手动 Cookie")).tag(GeminiWebCookieSource.manual)
                    }

                    if model.geminiWebCookieSource == .auto {
                        Text(L10n.string("自动模式只读 Chrome 中 gemini.google.com 的会话 Cookie；首次连接可能请求钥匙串授权，后台刷新不会弹窗。"))
                            .foregroundStyle(.secondary)
                        if model.geminiChromeProfiles.count > 1 || !model.geminiChromeProfileID.isEmpty {
                            Picker(L10n.string("Chrome 配置"), selection: Binding(
                                get: { model.geminiChromeProfileID },
                                set: { value in
                                    model.setGeminiChromeProfile(value)
                                    Task {
                                        if model.isExtendedProviderEnabled(.gemini) {
                                            await model.refreshGemini(allowInteraction: false)
                                        }
                                    }
                                }
                            )) {
                                if !model.geminiChromeProfiles.contains(where: { $0.id == model.geminiChromeProfileID }) {
                                    Text(L10n.string("原 Chrome 配置不可用")).tag(model.geminiChromeProfileID)
                                }
                                ForEach(model.geminiChromeProfiles) { profile in
                                    Text(profile.name).tag(profile.id)
                                }
                            }
                        }
                        Button(L10n.string("重新检测 Chrome 配置")) {
                            Task { await model.loadGeminiSettings() }
                        }
                    } else {
                        SecureField("Cookie header", text: $cookieInput)
                            .font(.system(.body, design: .monospaced))
                            .environment(\.layoutDirection, .leftToRight)
                        if model.geminiHasManualCookie {
                            Text(L10n.string("已保存 Cookie；留空可继续使用，输入新值可替换。"))
                                .foregroundStyle(.secondary)
                        }
                        Text(L10n.string("在 gemini.google.com/usage 打开浏览器开发者工具 Network，从已登录请求的 Request Headers 复制完整 Cookie。"))
                            .foregroundStyle(.secondary)
                    }

                    Button(model.geminiWebCookieSource == .manual && !cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                           ? L10n.string("保存并连接") : L10n.string("重新连接")) {
                        connect()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.geminiChecking || (model.geminiWebCookieSource == .manual
                        && cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !model.geminiHasManualCookie))

                    Link(L10n.string("打开 Gemini 用量页"), destination: GeminiWebAdapter.usagePageURL)
                    if model.geminiHasManualCookie {
                        Button(L10n.string("删除手动 Cookie"), role: .destructive) { confirmRemoval = true }
                    }
                } else {
                    Text(L10n.string("只读读取本机 ~/.gemini/oauth_creds.json，通过 Cloud Code Assist 接口查询各模型组额度。开启后自动同步到同一 Apple ID 的 iPhone 和 Watch，暂停采集会清除云端记录。"))
                    Text(L10n.string("AgentMeter 仅以只读方式读取本地凭据，不刷新或修改 ~/.gemini/oauth_creds.json；若令牌过期，请在终端重新运行 gemini 后重试。"))
                        .foregroundStyle(.secondary)
                    Button {
                        Task { await model.refreshGemini(allowInteraction: false) }
                    } label: {
                        Label(L10n.string("重新检测"), systemImage: "arrow.clockwise")
                    }
                    .disabled(!isEnabled || model.geminiChecking)
                }
            }

            if let message = inputError ?? model.geminiErrorMessage {
                Section(L10n.string("下一步")) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Gemini")
        .task { await model.loadGeminiSettings() }
        .confirmationDialog(L10n.string("删除手动 Cookie？"), isPresented: $confirmRemoval) {
            Button(L10n.string("删除手动 Cookie"), role: .destructive) {
                do {
                    try model.deleteGeminiManualCookie()
                    inputError = nil
                    cookieInput = ""
                } catch {
                    inputError = L10n.string("无法移除此 Mac 的凭据。")
                }
            }
            Button(L10n.string("取消"), role: .cancel) {}
        }
    }

    private func connect() {
        inputError = nil
        let trimmed = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.geminiUsageSource == .web && model.geminiWebCookieSource == .manual && !trimmed.isEmpty {
            do {
                try model.saveGeminiManualCookie(cookieInput)
                cookieInput = ""
            } catch let failure as GeminiWebAdapter.FetchError {
                inputError = failure == .invalidCookie
                    ? L10n.string("Cookie 格式无效，请复制完整的 Cookie header，且不要包含换行。")
                    : L10n.string("无法把凭据安全保存到此 Mac。")
                return
            } catch {
                inputError = L10n.string("无法把凭据安全保存到此 Mac。")
                return
            }
        }
        Task {
            if model.isExtendedProviderEnabled(.gemini) {
                await model.refreshGemini(allowInteraction: true)
            } else {
                _ = await model.setExtendedProviderEnabled(.gemini, enabled: true)
            }
        }
    }
}

private struct MacAutomaticProviderDetail: View {
    let provider: PlanProviderKind
    @ObservedObject var model: AppModel

    private var state: ProviderConnectionState { model.automaticPlanProviderState(provider) }

    var body: some View {
        Form {
            Section {
                ProviderDetailHeader(
                    name: provider.settingsDisplayName,
                    mark: provider.settingsMonogram,
                    tint: provider.settingsTint,
                    state: state
                )
                if MacExtendedProviderPreferences.tools.contains(provider.toolKind) {
                    if model.isExtendedProviderEnabled(provider.toolKind) {
                        Button(L10n.string("暂停采集")) {
                            Task { _ = await model.setExtendedProviderEnabled(provider.toolKind, enabled: false) }
                        }
                    } else {
                        Button(L10n.string("启用并检测")) {
                            Task { _ = await model.setExtendedProviderEnabled(provider.toolKind, enabled: true) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }

            Section(L10n.string("数据来源")) {
                Text(sourceDescription)
                Text(readOnlyNotice)
                    .foregroundStyle(.secondary)
            }

            if provider == .chatGPT {
                CodexResumeMonitorView(coordinator: model.codexResumeCoordinator)
            }

            if state != .connected {
                Section(L10n.string("下一步")) {
                    Text(nextStepDescription)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                Button {
                    Task { await model.refreshAutomaticProvider(provider) }
                } label: {
                    Label(L10n.string("重新检测"), systemImage: "arrow.clockwise")
                }
                .disabled(model.isCollecting)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(provider.settingsDisplayName)
    }

    private var readOnlyNotice: String {
        switch provider {
        case .cursor:
            L10n.string("AgentMeter 以只读方式访问 Cursor 本机登录数据库，不刷新 token，也不修改 Cursor 数据。")
        case .gemini:
            L10n.string("AgentMeter 仅以只读方式读取本地凭据，不刷新或修改 ~/.gemini/oauth_creds.json；若令牌过期，请在终端重新运行 gemini 后重试。")
        default:
            L10n.string("AgentMeter 不保存或接管登录流程；请先在对应 CLI 中完成登录。")
        }
    }

    private var sourceDescription: String {
        switch provider {
        case .chatGPT: L10n.string("用量由此 Mac 的 Codex CLI 登录自动采集。")
        case .claude: L10n.string("用量由此 Mac 的 Claude Code 登录自动采集。")
        case .cursor: L10n.string("用量由此 Mac 的 Cursor 登录自动采集。")
        case .windsurf: L10n.string("只读 Windsurf 本机额度缓存，不读取浏览器 Cookie。")
        case .jetBrainsAI: L10n.string("只读最近使用的 JetBrains IDE AI Assistant 额度文件。")
        case .zed: L10n.string("读取 Zed 本机 Keychain 登录并查询 Zed Cloud 额度。")
        case .gemini: L10n.string("只读读取本机 ~/.gemini/oauth_creds.json，通过 Cloud Code Assist 接口查询各模型组额度。开启后自动同步到同一 Apple ID 的 iPhone 和 Watch，暂停采集会清除云端记录。")
        case .copilot: ""
        case .kimiCode, .glmCoding, .miniMax, .arkCoding, .arkAgent, .antigravity: ""
        }
    }

    private var nextStepDescription: String {
        switch provider {
        case .chatGPT: L10n.string("在终端打开 Codex 并完成登录，然后回到这里重新检测。")
        case .claude: L10n.string("在终端运行 Claude Code 并使用 /login 完成登录，然后回到这里重新检测。")
        case .cursor: L10n.string("打开 Cursor 并完成登录，然后回到这里重新检测。")
        case .windsurf: L10n.string("打开 Windsurf 使用一次 AI 功能，然后回到这里重新检测。")
        case .jetBrainsAI: L10n.string("在 JetBrains IDE 中启用并使用 AI Assistant，然后回到这里重新检测。")
        case .zed: L10n.string("在 Zed 中完成登录，并允许 AgentMeter 只读访问对应 Keychain 项目。")
        case .gemini: L10n.string("在终端运行 gemini 并使用 Google 账号完成 OAuth 登录（不支持 API Key 或 Vertex AI 模式），然后回到这里重新检测。")
        case .copilot: ""
        case .kimiCode, .glmCoding, .miniMax, .arkCoding, .arkAgent, .antigravity: ""
        }
    }
}

private struct MacManualProviderDetail: View {
    let provider: ManualProviderKind
    @ObservedObject var model: AppModel

    @State private var state: ProviderConnectionState = .unconfigured
    @State private var enabled = false
    @State private var hasAnyCredential = false
    @State private var hasManualCredential = false
    @State private var region = ProviderRegion.global
    @State private var savedRegion = ProviderRegion.global
    @State private var keyInput = ""
    @State private var teamIDInput = ""
    @State private var message: String?
    @State private var busy = false
    @State private var confirmRemoval = false
    @State private var memberSearch = ""

    var body: some View {
        Form {
            Section {
                ProviderDetailHeader(
                    name: provider.settingsDisplayName,
                    mark: provider.settingsMonogram,
                    tint: provider.settingsTint,
                    state: state
                )

                if enabled && hasAnyCredential {
                    Button(L10n.string("暂停采集")) { Task { await setEnabled(false) } }
                        .disabled(busy)
                } else if hasAnyCredential {
                    Button(L10n.string("恢复采集")) { Task { await setEnabled(true) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                }
            }

            if provider == .copilot {
                Section(L10n.string("数据来源")) {
                    Text(L10n.string("粘贴可读取当前账号 Copilot 信息的 GitHub Token。Token 仅发送到固定的 GitHub API 地址；首版不支持 GitHub Enterprise 或自动登录。"))
                        .foregroundStyle(.secondary)
                }
            } else if provider == .miniMax {
                Section(L10n.string("数据来源")) {
                    Text(L10n.string("优先使用 MiniMax CLI 配置，手动 key 仅在没有可用 CLI 配置时回退；请求失败不会切换凭据。"))
                    Text(model.miniMaxStatus.source == "miniMaxCLI"
                         ? L10n.string("当前来源：MiniMax CLI")
                         : model.miniMaxStatus.source == "manualKeychain"
                            ? L10n.string("当前来源：本机手动回退 key") : L10n.string("当前来源：未配置"))
                    if let region = model.miniMaxStatus.region {
                        Text(region == .china ? L10n.string("实际查询区域：中国大陆") : L10n.string("实际查询区域：国际"))
                    }
                    Text(L10n.string("仅显示 general / M3 文本共享额度，不合并图片、视频或不同模型的独立额度池。"))
                    if let message = model.miniMaxStatus.message { Text(message).foregroundStyle(.orange) }
                    if let retryAt = model.miniMaxStatus.retryAt {
                        Text(L10n.format("可于 %@ 后重试", retryAt.formatted(date: .omitted, time: .standard)))
                    }
                    if let updated = model.miniMaxStatus.lastSuccess {
                        Text(L10n.format("上次成功：%@", updated.formatted(date: .abbreviated, time: .standard)))
                    }
                }
            } else if provider.category == .codingPlan {
                Section(L10n.string("数据来源")) {
                    Text(L10n.string("优先读取官方 CLI 或 Claude 配置；这里保存的 key 仅作回退。"))
                        .foregroundStyle(.secondary)
                }
            }

            if provider == .openAIAPI || provider == .anthropicAPI {
                Section(L10n.string("权限要求")) {
                    Text(provider == .openAIAPI
                         ? L10n.string("需要组织所有者创建的 OpenAI Admin API key；不显示 ChatGPT 订阅额度。")
                         : L10n.string("需要 Anthropic Admin API key；普通 API key 不可读取组织成本，也不显示 Claude 订阅额度。"))
                }
            }

            if provider == .cursorTeam {
                Section(L10n.string("权限要求")) {
                    Text(L10n.string("需要 Cursor Team 或 Enterprise 管理员创建的 Admin API key。团队成员与金额仅保留在此 Mac。"))
                }
            }

            Section {
                if provider.supportsRegion {
                    Picker(L10n.string("区域"), selection: $region) {
                        Text(L10n.string("中国大陆")).tag(ProviderRegion.china)
                        Text(L10n.string("国际")).tag(ProviderRegion.global)
                    }
                }

                if provider == .xAI {
                    credentialField("Management Key", placeholder: hasManualCredential ? "已保存，输入新 key 以替换" : "xai-…", text: $keyInput, secure: true)
                    credentialField("Team ID", placeholder: "输入 Team ID", text: $teamIDInput, secure: false)
                } else {
                    credentialField(
                        provider == .copilot ? "GitHub Token" : provider.category == .codingPlan
                            ? "手动回退 API key"
                            : (provider == .openAIAPI || provider == .anthropicAPI || provider == .cursorTeam ? "Admin API key" : "API key"),
                        placeholder: hasManualCredential ? "已保存，输入新 key 以替换" : provider.settingsPlaceholder,
                        text: $keyInput,
                        secure: true
                    )
                }

                Button {
                    Task { await saveAndVerify() }
                } label: {
                    HStack {
                        if busy { ProgressView().controlSize(.small) }
                        Text(L10n.string("连接并验证"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave || busy)

                if (state.needsRetry || provider == .miniMax), hasAnyCredential {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Button(L10n.string("重新验证")) { Task { await verify() } }
                            .disabled(busy || (provider == .miniMax && !model.miniMaxStatus.canQuery(now: context.date)))
                    }
                }

                if let message {
                    Label(message, systemImage: state.settingsIcon)
                        .foregroundStyle(state.settingsColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text(L10n.string("凭据"))
            } footer: {
                Text(provider == .cursorTeam
                     ? L10n.string("Admin API key、团队成员和金额仅保存在此 Mac，不会进入 iCloud 或发送到其他设备。")
                     : L10n.string("凭据仅保存在此 Mac。跨设备只分发清洗后的用量数据，绝不传输 API key。"))
            }

            if provider == .cursorTeam, let usage = model.cursorTeamUsage, usage.hasKnownUsage {
                cursorTeamDetails(usage)
            }

            if let url = provider.settingsConsoleURL(region: region) {
                Section {
                    Link(destination: url) {
                        Label(L10n.string("打开官方凭据控制台"), systemImage: "arrow.up.right.square")
                    }
                }
            }

            if hasManualCredential {
                Section {
                    Button(role: .destructive) { confirmRemoval = true } label: {
                        Label(
                            provider == .copilot ? L10n.string("删除 GitHub Token") : provider.category == .codingPlan ? L10n.string("删除回退 key") : L10n.string("移除凭据"),
                            systemImage: "trash"
                        )
                    }
                    .disabled(busy)
                } footer: {
                    Text(L10n.string("只会停止此 Mac 使用这份凭据，不会影响服务商账号或其他设备。"))
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(provider.settingsDisplayName)
        .task(id: provider) { load() }
        .confirmationDialog(
            provider == .copilot ? L10n.string("删除 GitHub Token？") : provider.category == .codingPlan ? L10n.string("删除手动回退 key？") : L10n.string("移除凭据？"),
            isPresented: $confirmRemoval
        ) {
            Button(provider == .copilot ? L10n.string("删除 GitHub Token") : provider.category == .codingPlan ? L10n.string("删除回退 key") : L10n.string("移除凭据"), role: .destructive) {
                Task { await removeCredential() }
            }
            Button(L10n.string("取消"), role: .cancel) {}
        }
    }

    @ViewBuilder
    private func credentialField(
        _ label: String,
        placeholder: String,
        text: Binding<String>,
        secure: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.string(label)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Group {
                if secure { SecureField(L10n.string(placeholder), text: text) }
                else { TextField(L10n.string(placeholder), text: text) }
            }
            .font(.system(.body, design: .monospaced))
            .environment(\.layoutDirection, .leftToRight)
        }
        .padding(.vertical, 3)
    }

    private var canSave: Bool {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let regionChanged = provider.supportsRegion && region != savedRegion
        if provider == .xAI {
            return !teamIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (!key.isEmpty || hasManualCredential)
        }
        return !key.isEmpty || (hasManualCredential && regionChanged)
    }

    @ViewBuilder
    private func cursorTeamDetails(_ usage: CursorTeamUsage) -> some View {
        Section(L10n.string("团队总览")) {
            LabeledContent(L10n.string("成员"), value: "\(usage.totalMembers)")
            LabeledContent(
                L10n.string("账期开始"),
                value: usage.subscriptionCycleStart.formatted(date: .abbreviated, time: .omitted)
            )
            if let included = usage.includedSpendCents {
                LabeledContent(L10n.string("套餐内用量"), value: dollars(cents: included))
            }
            LabeledContent(L10n.string("额外付费"), value: dollars(cents: usage.onDemandSpendCents))
        }
        Section(L10n.string("成员排行")) {
            TextField(L10n.string("搜索姓名或邮箱"), text: $memberSearch)
                .textFieldStyle(.roundedBorder)
            ForEach(filteredCursorMembers(usage)) { member in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(member.name.isEmpty ? member.email : member.name).fontWeight(.semibold)
                        Spacer()
                        Text(dollars(cents: member.totalUsageCents)).monospacedDigit()
                    }
                    HStack {
                        Text(member.email)
                        Spacer()
                        Text(member.role)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        if let included = member.includedSpendCents {
                            Text("\(L10n.string("套餐内用量")) \(dollars(cents: included))")
                        }
                        Text("\(L10n.string("额外付费")) \(dollars(cents: member.onDemandSpendCents))")
                        if let percent = member.totalPercentUsed {
                            Text("\(L10n.string("额度占用")) \(percent.formatted(.number.precision(.fractionLength(0...1))))%")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 3)
            }
        }
    }

    private func filteredCursorMembers(_ usage: CursorTeamUsage) -> [CursorTeamMemberUsage] {
        let query = memberSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return usage.members }
        return usage.members.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.email.localizedCaseInsensitiveContains(query)
        }
    }

    private func dollars(cents: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 4
        return formatter.string(from: NSDecimalNumber(decimal: cents / 100)) ?? "$—"
    }

    private func load() {
        resetTransientState()
        if provider == .miniMax, screenshotState == nil { model.inspectMiniMaxConfiguration() }
        if let screenshotState {
            state = screenshotState
            hasAnyCredential = screenshotState != .unconfigured
            hasManualCredential = hasAnyCredential
            enabled = screenshotState != .unconfigured && screenshotState != .disabled
            return
        }
        do {
            hasManualCredential = try manualCredentialExists()
            hasAnyCredential = try anyCredentialExists()
            region = ManualProviderPreferences.region(for: provider)
            savedRegion = region
            enabled = ManualProviderPreferences.isEnabled(provider, credentialExists: hasAnyCredential)
            if provider == .xAI { teamIDInput = try GrokManagementKeyStore.read()?.teamID ?? "" }
            state = !hasAnyCredential ? .unconfigured : (enabled ? model.manualProviderState(provider) : .disabled)
        } catch {
            state = .storageFailure
            message = L10n.string("无法读取此 Mac 保存的凭据。")
        }
    }

    private func resetTransientState() {
        state = .unconfigured
        enabled = false
        hasAnyCredential = false
        hasManualCredential = false
        region = .global
        savedRegion = .global
        keyInput = ""
        teamIDInput = ""
        message = nil
        busy = false
        confirmRemoval = false
    }

    private var screenshotState: ProviderConnectionState? {
        guard ProcessInfo.processInfo.arguments.contains("--agentmeter-screenshot-provider-settings") else { return nil }
        return switch provider {
        case .kimiCode: .unconfigured
        case .glmCoding: .connected
        case .miniMax: .disabled
        case .kimiAPI: .checking
        case .deepSeek: .invalidCredential
        case .openRouter: .pendingVerification(.networkFailure)
        case .xAI: .storageFailure
        case .openAIAPI: .connected
        case .anthropicAPI: .disabled
        case .cursorTeam: .connected
        case .typesafe, .perplexity: .disabled
        case .copilot: .unconfigured
        }
    }

    private func saveAndVerify() async {
        busy = true
        defer { busy = false }
        do {
            try saveManualCredential()
            hasManualCredential = true
            hasAnyCredential = true
            ManualProviderPreferences.setRegion(region, for: provider)
            savedRegion = region
            ManualProviderPreferences.setEnabled(true, for: provider)
            enabled = true
            await verify(clearInputOnSuccess: true)
        } catch {
            state = .storageFailure
            message = L10n.string("无法把凭据安全保存到此 Mac。")
        }
    }

    private func verify(clearInputOnSuccess: Bool = false) async {
        busy = true
        state = .checking
        message = L10n.string("正在验证并读取数据…")
        defer { busy = false }
        let generation = await ManualProviderOperationGate.shared.begin(provider)
        let result = await model.refreshManualProvider(provider)
        guard await ManualProviderOperationGate.shared.isCurrent(generation, for: provider),
              ManualProviderPreferences.isEnabled(provider, credentialExists: true) else { return }
        state = result
        switch result {
        case .connected:
            if let tool = provider.toolKind,
               model.isDeviceCodingCloudSyncPending(tool) {
                message = L10n.string("已连接，本机数据已更新；正在等待 iCloud 同步。")
            } else {
                message = L10n.string("已连接，数据已更新。")
            }
            if clearInputOnSuccess { keyInput = "" }
        case .invalidCredential: message = L10n.string("凭据无效，请检查后重试。")
        case .pendingVerification: message = L10n.string("凭据已保存，暂时无法验证。")
        case .unconfigured: message = L10n.string("没有找到可用凭据。")
        default: message = result.settingsLabel
        }
    }

    private func setEnabled(_ value: Bool) async {
        busy = true
        defer { busy = false }
        if !value { await ManualProviderOperationGate.shared.invalidate(provider) }
        ManualProviderPreferences.setEnabled(value, for: provider)
        enabled = value
        if value { await verify() }
        else {
            let cloudCleanupComplete = await model.disableManualProvider(provider)
            state = .disabled
            message = cloudCleanupComplete
                ? L10n.string("已停用，凭据仍安全保存在此 Mac。")
                : L10n.string("已停止此 Mac 采集；iCloud 旧快照将在联网后重试清理。")
        }
    }

    private func removeCredential() async {
        busy = true
        defer { busy = false }
        await ManualProviderOperationGate.shared.invalidate(provider)
        do {
            try deleteManualCredential()
            hasManualCredential = false
            keyInput = ""
            teamIDInput = ""
            hasAnyCredential = try anyCredentialExists()
            if provider.category == .codingPlan, provider != .copilot, hasAnyCredential {
                state = enabled ? await model.refreshManualProvider(provider) : .disabled
                message = L10n.string("已删除手动回退 key；自动配置仍可继续采集。")
            } else {
                ManualProviderPreferences.setEnabled(false, for: provider)
                enabled = false
                let cloudCleanupComplete = await model.disableManualProvider(provider)
                state = .unconfigured
                message = cloudCleanupComplete
                    ? L10n.string("已从此 Mac 移除凭据。")
                    : L10n.string("已移除此 Mac 凭据；iCloud 旧快照将在联网后重试清理。")
            }
        } catch {
            state = .storageFailure
            message = L10n.string("无法移除此 Mac 的凭据。")
        }
    }

    private func anyCredentialExists() throws -> Bool {
        if provider.category == .codingPlan, let tool = provider.toolKind {
            return try MacCodingCredentialResolver.resolve(tool: tool, manualRegion: region) != nil
        }
        return try manualCredentialExists()
    }

    private func manualCredentialExists() throws -> Bool {
        switch provider {
        case .kimiCode: try ProviderCredentialStore.read(kind: .kimiCode)?.isEmpty == false
        case .glmCoding: try ProviderCredentialStore.read(kind: .glmCoding)?.isEmpty == false
        case .miniMax: try ProviderCredentialStore.read(kind: .miniMax)?.isEmpty == false
        case .kimiAPI: try ProviderCredentialStore.read(kind: .kimiAPI)?.isEmpty == false
        case .deepSeek: try DeepSeekKeyStore.read()?.isEmpty == false
        case .openRouter: try OpenRouterKeyStore.read()?.isEmpty == false
        case .xAI: try GrokManagementKeyStore.read() != nil
        case .openAIAPI: try ProviderCredentialStore.read(kind: .openAIAdmin)?.isEmpty == false
        case .anthropicAPI: try ProviderCredentialStore.read(kind: .anthropicAdmin)?.isEmpty == false
        case .cursorTeam: try ProviderCredentialStore.read(kind: .cursorAdmin)?.isEmpty == false
        case .perplexity: try ProviderCredentialStore.read(kind: .perplexityCookie, allowInteraction: false)?.isEmpty == false
        case .typesafe: try ProviderCredentialStore.read(kind: .typesafeCookie)?.isEmpty == false
        case .copilot: try ProviderCredentialStore.read(kind: .copilot)?.isEmpty == false
        }
    }

    private func saveManualCredential() throws {
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case .kimiCode: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .kimiCode) }
        case .glmCoding: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .glmCoding) }
        case .miniMax: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .miniMax) }
        case .kimiAPI: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .kimiAPI) }
        case .deepSeek: if !key.isEmpty { try DeepSeekKeyStore.save(apiKey: key) }
        case .openRouter: if !key.isEmpty { try OpenRouterKeyStore.save(apiKey: key) }
        case .xAI:
            guard let merged = ManualProviderCredentialMerge.xAI(
                existing: try GrokManagementKeyStore.read(),
                managementKeyInput: key,
                teamIDInput: teamIDInput
            ) else { throw CredentialError.missing }
            try GrokManagementKeyStore.save(credentials: merged)
        case .openAIAPI: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .openAIAdmin) }
        case .anthropicAPI: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .anthropicAdmin) }
        case .cursorTeam: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .cursorAdmin) }
        case .perplexity: if !key.isEmpty { try ProviderCredentialStore.save(PerplexityCookieHeader.normalize(key), kind: .perplexityCookie) }
        case .typesafe: if !key.isEmpty { try ProviderCredentialStore.save(TypeSafeCookieHeader.normalize(key), kind: .typesafeCookie) }
        case .copilot: if !key.isEmpty { try ProviderCredentialStore.save(key, kind: .copilot) }
        }
    }

    private func deleteManualCredential() throws {
        switch provider {
        case .kimiCode: try ProviderCredentialStore.delete(kind: .kimiCode)
        case .glmCoding: try ProviderCredentialStore.delete(kind: .glmCoding)
        case .miniMax: try ProviderCredentialStore.delete(kind: .miniMax)
        case .kimiAPI: try ProviderCredentialStore.delete(kind: .kimiAPI)
        case .deepSeek: try DeepSeekKeyStore.delete()
        case .openRouter: try OpenRouterKeyStore.delete()
        case .xAI: try GrokManagementKeyStore.delete()
        case .openAIAPI: try ProviderCredentialStore.delete(kind: .openAIAdmin)
        case .anthropicAPI: try ProviderCredentialStore.delete(kind: .anthropicAdmin)
        case .cursorTeam: try ProviderCredentialStore.delete(kind: .cursorAdmin)
        case .perplexity: try ProviderCredentialStore.delete(kind: .perplexityCookie)
        case .typesafe: try ProviderCredentialStore.delete(kind: .typesafeCookie)
        case .copilot: try ProviderCredentialStore.delete(kind: .copilot)
        }
    }

    private enum CredentialError: Error { case missing }
}

private struct ProviderSidebarRow: View {
    let name: String
    let mark: String
    let tint: Color
    let state: ProviderConnectionState

    var body: some View {
        HStack(spacing: 9) {
            ProviderMark(mark: mark, tint: tint)
            Text(name).lineLimit(1)
            Spacer(minLength: 4)
            Image(systemName: state.settingsIcon)
                .foregroundStyle(state.settingsColor)
                .help(state.settingsLabel)
                .accessibilityLabel(state.settingsLabel)
        }
    }
}

private struct ProviderDetailHeader: View {
    let name: String
    let mark: String
    let tint: Color
    let state: ProviderConnectionState

    var body: some View {
        HStack(spacing: 12) {
            ProviderMark(mark: mark, tint: tint, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.title2.weight(.semibold))
                Label(state.settingsLabel, systemImage: state.settingsIcon)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(state.settingsColor)
            }
            Spacer()
        }
        .padding(.vertical, 4)
    }
}

private struct ProviderMark: View {
    let mark: String
    let tint: Color
    var size: CGFloat = 24

    var body: some View {
        Text(mark)
            .font(.system(size: size * 0.36, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct MacAppStoreDownloadSection: View {
    private static let appStoreURL = URL(
        string: "https://apps.apple.com/app/apple-store/id6781480047?pt=75343804&ct=mac&mt=8"
    )!
    private static let qrCodeImage: NSImage? = {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(Self.appStoreURL.absoluteString.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scaledImage = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = CIContext().createCGImage(scaledImage, from: scaledImage.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaledImage.extent.width, height: scaledImage.extent.height))
    }()

    var body: some View {
        Section(L10n.string("App Store 版本")) {
            HStack(alignment: .center, spacing: 18) {
                if let qrCodeImage = Self.qrCodeImage {
                    Image(nsImage: qrCodeImage)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 104, height: 104)
                        .padding(12)
                        .background(Color.white)
                        .overlay {
                            Rectangle()
                                .stroke(Color.black.opacity(0.12), lineWidth: 1)
                        }
                        .accessibilityLabel(L10n.string("AgentMeter App Store 下载二维码"))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.string("在 iPhone 和 Apple Watch 上查看 AgentMeter 用量。"))
                        .font(.headline)
                    Text(L10n.string("使用 iPhone 扫描二维码，或直接打开 App Store。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Link(destination: Self.appStoreURL) {
                        Label(L10n.string("在 App Store 下载"), systemImage: "arrow.up.right.square")
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }
}

private struct MacAboutSettingsView: View {
    private static let githubURL = URL(string: "https://github.com/dothinkerlab/AgentMeter")!
    private static let bugReportURL = URL(
        string: "https://github.com/dothinkerlab/AgentMeter/issues/new?template=bug_report.yml"
    )!
    @ObservedObject var model: AppModel
    @State private var diagnosticDocument = MacDiagnosticDocument(text: "")
    @State private var diagnosticFilename = "AgentMeter-Diagnostics.txt"
    @State private var isExportingDiagnostics = false
    @State private var diagnosticExportError: String?

    var body: some View {
        Form {
            Section {
                LabeledContent(L10n.string("版本"), value: MacBuildMetadata.aboutVersion)
                Link("GitHub", destination: Self.githubURL)
                MacUpdateSettingsRow(updater: model.appUpdater)
                Link(L10n.string("反馈问题"), destination: Self.bugReportURL)
                Button(action: exportDiagnostics) {
                    Label(L10n.string("导出脱敏诊断"), systemImage: "square.and.arrow.up")
                }
                Text(L10n.string("仅包含同步状态和更新时间，不包含 Token、API Key、Keychain、原始日志或账单金额。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            MacAppStoreDownloadSection()
        }
        .formStyle(.grouped)
        .navigationTitle(L10n.string("关于 AgentMeter"))
        .fileExporter(
            isPresented: $isExportingDiagnostics,
            document: diagnosticDocument,
            contentType: .plainText,
            defaultFilename: diagnosticFilename
        ) { result in
            if case .failure(let error) = result {
                diagnosticExportError = error.localizedDescription
            }
        }
        .alert(
            L10n.string("诊断导出失败"),
            isPresented: Binding(
                get: { diagnosticExportError != nil },
                set: { if !$0 { diagnosticExportError = nil } }
            )
        ) {
            Button(L10n.string("好"), role: .cancel) {}
        } message: {
            Text(diagnosticExportError ?? "")
        }
    }

    private func exportDiagnostics() {
        let report = makeDiagnosticReport()
        diagnosticDocument = MacDiagnosticDocument(text: report.text)
        diagnosticFilename = report.suggestedFilename
        isExportingDiagnostics = true
    }

    private func makeDiagnosticReport() -> AgentMeterDiagnosticReport {
        let localServices = [
            status("DeepSeek", model.deepSeekBalance),
            status("OpenRouter", model.openRouterUsage),
            status("xAI API", model.grokAPIUsage),
            status("Kimi API", model.kimiAPIBalance),
            status("OpenAI API", model.openAIAPIUsage),
            status("Anthropic API", model.anthropicAPIUsage),
            status("Cursor Team", model.cursorTeamUsage),
        ].compactMap { $0 } + MacTypeSafeDiagnostics.statuses(for: model.typesafeUsage) + MacPerplexityDiagnostics.statuses(for: model.perplexityUsage)

        return AgentMeterDiagnosticReport(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—",
            appBuild: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—",
            platform: "Mac",
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            snapshots: model.snapshots,
            localServices: localServices,
            cloudSyncPendingTools: model.deviceCodingCloudSyncPendingTools
        )
    }

    private func status(
        _ service: String,
        _ value: DeepSeekBalance?
    ) -> AgentMeterDiagnosticReport.LocalServiceStatus? {
        value.map { .init(service: service, confidence: $0.confidence, staleReason: $0.staleReason, updatedAt: $0.updatedAt) }
    }

    private func status(
        _ service: String,
        _ value: OpenRouterUsage?
    ) -> AgentMeterDiagnosticReport.LocalServiceStatus? {
        value.map { .init(service: service, confidence: $0.confidence, staleReason: $0.staleReason, updatedAt: $0.updatedAt) }
    }

    private func status(
        _ service: String,
        _ value: GrokAPIUsage?
    ) -> AgentMeterDiagnosticReport.LocalServiceStatus? {
        value.map { .init(service: service, confidence: $0.confidence, staleReason: $0.staleReason, updatedAt: $0.updatedAt) }
    }

    private func status(
        _ service: String,
        _ value: KimiAPIBalance?
    ) -> AgentMeterDiagnosticReport.LocalServiceStatus? {
        value.map { .init(service: service, confidence: $0.confidence, staleReason: $0.staleReason, updatedAt: $0.updatedAt) }
    }

    private func status(
        _ service: String,
        _ value: APICostUsage?
    ) -> AgentMeterDiagnosticReport.LocalServiceStatus? {
        value.map { .init(service: service, confidence: $0.confidence, staleReason: $0.staleReason, updatedAt: $0.updatedAt) }
    }

    private func status(
        _ service: String,
        _ value: CursorTeamUsage?
    ) -> AgentMeterDiagnosticReport.LocalServiceStatus? {
        value.map { .init(service: service, confidence: $0.confidence, staleReason: $0.staleReason, updatedAt: $0.updatedAt) }
    }
}

private struct MacDiagnosticDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let data = text.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return FileWrapper(regularFileWithContents: data)
    }
}

private extension PlanProviderKind {
    var settingsDisplayName: String {
        switch self {
        case .chatGPT: "ChatGPT"
        case .claude: "Claude"
        case .cursor: "Cursor"
        case .copilot: "GitHub Copilot"
        case .windsurf: "Windsurf"
        case .jetBrainsAI: "JetBrains AI"
        case .zed: "Zed"
        case .antigravity: MacDisplayItemID.antigravity.settingsDisplayName
        case .gemini: "Gemini"
        case .arkCoding: "Ark Coding Plan"
        case .arkAgent: "Ark Agent Plan"
        default: manualProvider!.settingsDisplayName
        }
    }
    var settingsMonogram: String {
        switch self {
        case .chatGPT: ">_"
        case .claude: "✱"
        case .cursor: "C"
        case .copilot: "GH"
        case .windsurf: "W"
        case .jetBrainsAI: "JB"
        case .zed: "Z"
        case .antigravity: "G"
        case .gemini: "✦"
        case .arkCoding, .arkAgent: "Ark"
        default: manualProvider!.settingsMonogram
        }
    }
    var settingsTint: Color {
        switch self {
        case .chatGPT: Color(red: 0.06, green: 0.62, blue: 0.45)
        case .claude: Color(red: 0.82, green: 0.38, blue: 0.23)
        case .cursor: Color(red: 0.12, green: 0.12, blue: 0.14)
        case .copilot: Color(red: 0.24, green: 0.24, blue: 0.28)
        case .windsurf: Color(red: 0.10, green: 0.55, blue: 0.72)
        case .jetBrainsAI: Color(red: 0.64, green: 0.20, blue: 0.78)
        case .zed: Color(red: 0.28, green: 0.46, blue: 0.31)
        case .antigravity: .blue
        case .gemini: Color(red: 0.31, green: 0.42, blue: 0.95)
        case .arkCoding, .arkAgent: .blue
        default: manualProvider!.settingsTint
        }
    }
}

private extension ManualProviderKind {
    var settingsDisplayName: String {
        switch self {
        case .kimiCode: "Kimi Code"
        case .glmCoding: "GLM Coding Plan"
        case .miniMax: "MiniMax Token Plan"
        case .kimiAPI: "Kimi API"
        case .deepSeek: "DeepSeek"
        case .openRouter: "OpenRouter"
        case .xAI: L10n.string("xAI API 账单")
        case .openAIAPI: L10n.string("OpenAI API 账单")
        case .anthropicAPI: L10n.string("Anthropic API 账单")
        case .cursorTeam: L10n.string("Cursor 团队用量")
        case .typesafe: "TypeSafe API (Jev)"
        case .perplexity: L10n.string("Perplexity 账户积分")
        case .copilot: "GitHub Copilot"
        }
    }
    var settingsPlaceholder: String {
        switch self {
        case .openRouter: "sk-or-v1-…"
        case .xAI: "xai-…"
        case .openAIAPI: "sk-admin-…"
        case .anthropicAPI: "sk-ant-admin-…"
        case .cursorTeam: "key_…"
        case .copilot: "github_pat_…"
        default: "sk-…"
        }
    }
    var settingsMonogram: String {
        switch self {
        case .kimiCode, .kimiAPI: "K"
        case .glmCoding: "GLM"
        case .miniMax: "MM"
        case .deepSeek: "DS"
        case .openRouter: "OR"
        case .xAI: "xAI"
        case .openAIAPI: "OA"
        case .anthropicAPI: "A"
        case .cursorTeam: "CT"
        case .typesafe: "TS"
        case .perplexity: "P"
        case .copilot: "GH"
        }
    }
    var settingsTint: Color {
        switch self {
        case .kimiCode, .kimiAPI: Color(red: 0.12, green: 0.15, blue: 0.20)
        case .glmCoding: Color(red: 0.12, green: 0.38, blue: 0.85)
        case .miniMax: Color(red: 0.43, green: 0.20, blue: 0.82)
        case .deepSeek: Color(red: 0.25, green: 0.36, blue: 0.88)
        case .openRouter: Color(red: 0.36, green: 0.23, blue: 0.82)
        case .xAI: Color(red: 0.12, green: 0.12, blue: 0.13)
        case .openAIAPI: Color(red: 0.04, green: 0.55, blue: 0.42)
        case .anthropicAPI: Color(red: 0.76, green: 0.32, blue: 0.21)
        case .cursorTeam: Color(red: 0.12, green: 0.12, blue: 0.14)
        case .perplexity: .teal
        case .typesafe: Color(red: 0.28, green: 0.35, blue: 0.40)
        case .copilot: Color(red: 0.24, green: 0.24, blue: 0.28)
        }
    }
    func settingsConsoleURL(region: ProviderRegion) -> URL? {
        switch (self, region) {
        case (.kimiCode, _): URL(string: "https://www.kimi.com/code/console")
        case (.kimiAPI, _): URL(string: "https://platform.kimi.com/console/api-keys")
        case (.glmCoding, .china): URL(string: "https://open.bigmodel.cn/usercenter/proj-mgmt/apikeys")
        case (.glmCoding, .global): URL(string: "https://z.ai/manage-apikey/apikey-list")
        case (.miniMax, .china): URL(string: "https://platform.minimaxi.com/console/access?tab=api-keys")
        case (.miniMax, .global): URL(string: "https://platform.minimax.io/console/access")
        case (.deepSeek, _): URL(string: "https://platform.deepseek.com/api_keys")
        case (.openRouter, _): URL(string: "https://openrouter.ai/keys")
        case (.xAI, _): URL(string: "https://console.x.ai/home")
        case (.openAIAPI, _): URL(string: "https://platform.openai.com/settings/organization/admin-keys")
        case (.anthropicAPI, _): URL(string: "https://console.anthropic.com/settings/admin-keys")
        case (.cursorTeam, _): URL(string: "https://cursor.com/dashboard/settings")
        case (.perplexity, _): PerplexityCreditsAdapter.usageURL
        case (.typesafe, _): TypeSafeBillingAdapter.billingURL
        case (.copilot, _): URL(string: "https://github.com/settings/tokens")
        }
    }
}

private extension MacDisplayItemID {
    var settingsDisplayName: String {
        switch self {
        case .codex: "ChatGPT"
        case .claudeCode: "Claude"
        case .cursor: "Cursor"
        case .kimiCode: ManualProviderKind.kimiCode.settingsDisplayName
        case .glmCoding: ManualProviderKind.glmCoding.settingsDisplayName
        case .miniMax: ManualProviderKind.miniMax.settingsDisplayName
        case .openAIAPI: ManualProviderKind.openAIAPI.settingsDisplayName
        case .anthropicAPI: ManualProviderKind.anthropicAPI.settingsDisplayName
        case .kimiAPI: ManualProviderKind.kimiAPI.settingsDisplayName
        case .deepSeek: ManualProviderKind.deepSeek.settingsDisplayName
        case .openRouter: ManualProviderKind.openRouter.settingsDisplayName
        case .xAI: ManualProviderKind.xAI.settingsDisplayName
        case .cursorTeam: ManualProviderKind.cursorTeam.settingsDisplayName
        case .typesafe: ManualProviderKind.typesafe.settingsDisplayName
        case .perplexity: ManualProviderKind.perplexity.settingsDisplayName
        case .copilot: "GitHub Copilot"
        case .windsurf: "Windsurf"
        case .jetBrainsAI: "JetBrains AI"
        case .zed: "Zed"
        case .antigravity: healthDisplayName
        case .gemini: "Gemini"
        case .arkCoding: "Ark Coding Plan"
        case .arkAgent: "Ark Agent Plan"
        }
    }
    var settingsMonogram: String {
        switch self {
        case .codex: ">_"
        case .claudeCode: "✱"
        case .cursor: "C"
        case .copilot: "GH"
        case .windsurf: "W"
        case .jetBrainsAI: "JB"
        case .zed: "Z"
        case .antigravity: "G"
        case .gemini: "✦"
        case .arkCoding, .arkAgent: "Ark"
        default: manualProvider!.settingsMonogram
        }
    }
    var settingsTint: Color {
        switch self {
        case .codex: Color(red: 0.06, green: 0.62, blue: 0.45)
        case .claudeCode: Color(red: 0.82, green: 0.38, blue: 0.23)
        case .cursor: Color(red: 0.12, green: 0.12, blue: 0.14)
        case .copilot: Color(red: 0.24, green: 0.24, blue: 0.28)
        case .windsurf: Color(red: 0.10, green: 0.55, blue: 0.72)
        case .jetBrainsAI: Color(red: 0.64, green: 0.20, blue: 0.78)
        case .zed: Color(red: 0.28, green: 0.46, blue: 0.31)
        case .antigravity: .blue
        case .gemini: Color(red: 0.31, green: 0.42, blue: 0.95)
        case .arkCoding, .arkAgent: .blue
        default: manualProvider!.settingsTint
        }
    }
}

extension ProviderConnectionState {
    var settingsLabel: String {
        switch self {
        case .unconfigured: L10n.string("未配置")
        case .disabled: L10n.string("已停用")
        case .checking: L10n.string("验证中")
        case .connected: L10n.string("已连接")
        case .pendingVerification: L10n.string("待验证")
        case .invalidCredential: L10n.string("凭据无效")
        case .storageFailure: L10n.string("读取失败")
        }
    }
    var settingsIcon: String {
        switch self {
        case .connected: "checkmark.circle.fill"
        case .invalidCredential, .storageFailure: "exclamationmark.triangle.fill"
        case .pendingVerification: "wifi.exclamationmark"
        case .disabled: "pause.circle.fill"
        case .unconfigured: "circle.dashed"
        case .checking: "arrow.triangle.2.circlepath"
        }
    }
    var settingsColor: Color {
        switch self {
        case .connected: .green
        case .invalidCredential, .storageFailure: .red
        case .pendingVerification: .orange
        default: .secondary
        }
    }
    var needsRetry: Bool {
        switch self { case .pendingVerification, .invalidCredential: true; default: false }
    }
}

private struct MacUpdateSettingsRow: View {
    @ObservedObject var updater: MacAppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(L10n.string("检测更新")) { updater.checkForUpdates() }
                .disabled(updater.isBusy)
            switch updater.state {
            case .idle: EmptyView()
            case .checking:
                Label(L10n.string("正在检测更新…"), systemImage: "arrow.triangle.2.circlepath")
            case .upToDate:
                Text(L10n.string("当前已是最新版本"))
            case .downloading(let progress):
                Text(L10n.string("正在下载安装包…"))
                if let progress {
                    ProgressView(value: progress)
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                } else { ProgressView().controlSize(.small) }
            case .verifying:
                Text(L10n.string("正在校验安装包…"))
            case .completed(let url):
                Text(L10n.string("安装包已保存到下载文件夹"))
                Text(url.lastPathComponent).font(.caption).textSelection(.enabled)
                HStack {
                    Button(L10n.string("在 Finder 中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    Button(L10n.string("打开安装包")) { NSWorkspace.shared.open(url) }
                }
            case .failed(let message):
                Text(L10n.string("更新失败") + "：" + message)
                    .foregroundStyle(.red)
            }
        }
        .font(.callout)
    }
}
