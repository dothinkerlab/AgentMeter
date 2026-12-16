import SwiftUI
import AppKit
import AgentMeterCore

struct AntigravityAppBridgeView: View {
    @ObservedObject var coordinator: AntigravityAppResumeCoordinator
    @State private var showingIntroduction = false
    @State private var manualCandidate: AntigravityAppResumeCandidate?
    @State private var testConversationID = ""
    @State private var testPrompt = "继续"
    @State private var showingPoC = false

    var body: some View {
        Section(L10n.string("Antigravity 桌面版自动恢复（伴生插件）")) {
            statusRow

            Text(L10n.string("在 ~/.gemini/config/plugins/agentmeter-antigravity-bridge 安装伴生插件（Stop Hook + Sidecar）。只需在 Antigravity 插件页启用 AgentMeter Bridge 插件即可自动拉起后台 Sidecar（无需在 Automations 中单独启用）；AgentMeter 不会修改 Antigravity 的 config.json。"))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                switch coordinator.bridgeStatus {
                case .notInstalled:
                    Button(L10n.string("安装伴生插件")) { coordinator.installBridge() }
                case .needsUpdate:
                    Button(L10n.string("更新伴生插件")) { coordinator.installBridge() }
                case .waitingForEnable, .connected, .degraded:
                    Button(L10n.string("刷新桥接状态")) { coordinator.refreshBridgeStatus() }
                }
                if coordinator.isBridgeInstalled {
                    Button(L10n.string("卸载伴生插件")) { coordinator.uninstallBridge() }
                }
                Spacer()
                if let url = URL(string: "customization://agentmeter-antigravity-bridge") {
                    Link(L10n.string("打开插件页"), destination: url)
                        .font(.caption)
                }
            }

            if let message = coordinator.bridgeMessage, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Toggle(L10n.string("自动恢复桌面版会话"), isOn: Binding(
                get: { coordinator.enabled },
                set: { value in
                    if value && !coordinator.hasSeenIntroduction {
                        showingIntroduction = true
                    } else {
                        coordinator.setEnabled(value)
                    }
                }
            ))
            .disabled(!coordinator.isBridgeInstalled || coordinator.storageFailed)

            if coordinator.storageFailed {
                Text(L10n.string("桌面版监测记录无法读取或保存，已暂停自动恢复。"))
                    .foregroundStyle(.red)
            }

            if let stopDebug = coordinator.lastStopDebug {
                let date = Date(timeIntervalSince1970: stopDebug.timestamp)
                Text(L10n.format(
                    "最近 Stop Hook：%@（%@ · %@）",
                    date.formatted(date: .abbreviated, time: .shortened),
                    stopDebug.surface,
                    stopDebug.terminationReason
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            DisclosureGroup(L10n.string("测试桥接投递（PoC）"), isExpanded: $showingPoC) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(L10n.string("桌面版会话 UUID"), text: $testConversationID)
                    TextField(L10n.string("测试消息"), text: $testPrompt)
                    HStack {
                        Button(L10n.string("发送测试消息")) {
                            Task { await coordinator.runBridgeTest(conversationID: testConversationID, prompt: testPrompt) }
                        }
                        .disabled(coordinator.isTesting || UUID(uuidString: testConversationID.trimmingCharacters(in: .whitespacesAndNewlines)) == nil)
                        if coordinator.isTesting {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if let result = coordinator.testResultMessage, !result.isEmpty {
                        Text(result)
                            .font(.caption)
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
            }
        }
        .alert(L10n.string("开启 Antigravity 桌面版自动恢复？"), isPresented: $showingIntroduction) {
            Button(L10n.string("开启自动恢复")) { coordinator.setEnabled(true) }
            Button(L10n.string("取消"), role: .cancel) {}
        } message: {
            Text(L10n.string("仅处理开启后经 Stop Hook 新上报的桌面版额度中断。额度双桶恢复后通过伴生 Sidecar 调用 agentapi send-message 投递一次“继续”；结果待确认时不会自动重试。"))
        }

        if !coordinator.pending.isEmpty {
            Section(L10n.string("待恢复桌面版会话")) {
                ForEach(coordinator.pending) { candidate in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(candidate.projectName ?? L10n.string("未命名项目"))
                            .font(.headline)
                        HStack(spacing: 8) {
                            Text(String(candidate.conversationID.prefix(8)))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if let model = candidate.modelName, !model.isEmpty {
                                Text(model)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !coordinator.enabled {
                            Text(L10n.string("已暂停"))
                                .foregroundStyle(.secondary)
                        } else {
                            switch coordinator.checks[candidate.id] {
                            case .blocked(let reason):
                                Label(L10n.string("需要处理"), systemImage: "exclamationmark.circle")
                                    .foregroundStyle(.orange)
                                Text(reason.message)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            case .waiting:
                                Label(L10n.string("等待额度"), systemImage: "clock")
                            case .checking:
                                Text(L10n.string("核验中…"))
                                    .foregroundStyle(.secondary)
                            case nil:
                                Text(L10n.string("等待核验"))
                                    .foregroundStyle(.secondary)
                            }
                            if let nextDate = coordinator.nextChecks[candidate.id] {
                                Text(L10n.format("预计重新检查：%@", nextDate.formatted(date: .abbreviated, time: .shortened)))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack {
                            Button(L10n.string("手动恢复…")) { manualCandidate = candidate }
                                .disabled(coordinator.isBusy)
                            Button(L10n.string("取消恢复")) { coordinator.cancel(id: candidate.id) }
                                .disabled(coordinator.isSending)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .alert(L10n.string("通过伴生插件恢复此桌面版会话？"), isPresented: Binding(
                get: { manualCandidate != nil },
                set: { if !$0 { manualCandidate = nil } }
            ), presenting: manualCandidate) { candidate in
                Button(L10n.string("启动恢复")) {
                    Task { await coordinator.sendManually(candidate: candidate) }
                }
                Button(L10n.string("取消"), role: .cancel) {}
            } message: { candidate in
                Text(L10n.format("将经由 Sidecar 向会话 %@ 投递一次“继续”。", String(candidate.conversationID.prefix(8))))
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch coordinator.bridgeStatus {
        case .notInstalled:
            Label(L10n.string("未安装伴生插件"), systemImage: "puzzlepiece.extension")
                .foregroundStyle(.secondary)
        case .needsUpdate(let version):
            Label(L10n.format("伴生插件需要更新（当前：%@）", version ?? "—"), systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .waitingForEnable:
            Label(L10n.string("只需在 Antigravity 插件页启用 AgentMeter Bridge 插件即可自动拉起后台 Sidecar（无需在 Automations 中单独启用）"), systemImage: "clock")
                .foregroundStyle(.orange)
        case .connected(let heartbeat):
            VStack(alignment: .leading, spacing: 2) {
                Label(L10n.string("桥接已连接"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(L10n.format("agentapi 就绪（--as-user：%@）", heartbeat.supportsAsUser ? L10n.string("支持") : L10n.string("未声明")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .degraded(let reason, _):
            Label(L10n.format("桥接异常：%@", reason), systemImage: "exclamationmark.circle")
                .foregroundStyle(.orange)
        }
    }
}
