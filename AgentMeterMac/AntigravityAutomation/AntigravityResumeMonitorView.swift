import SwiftUI
import AppKit
import AgentMeterCore

struct AntigravityResumeMonitorView: View {
    @ObservedObject var coordinator: AntigravityResumeCoordinator
    @State private var showingIntroduction = false
    @State private var manualCandidate: AntigravityResumeCandidate?

    var body: some View {
        Section(L10n.string("Antigravity CLI 自动恢复")) {
            Toggle(L10n.string("自动恢复 CLI 会话"), isOn: Binding(
                get: { coordinator.enabled },
                set: { value in
                    if value && !coordinator.hasSeenIntroduction {
                        showingIntroduction = true
                    } else {
                        coordinator.setEnabled(value)
                    }
                }
            ))
            .disabled(coordinator.storageFailed)

            Label(
                coordinator.overallStatus,
                systemImage: coordinator.enabled ? "arrow.triangle.2.circlepath" : "pause.circle"
            )
            .font(.headline)

            Text(L10n.string("无需安装插件。监测独立 Antigravity CLI（agy）会话，当所属模型组的 5 小时与周额度均恢复且会话空闲未被占用时，执行一次 agy -p \"继续\" --conversation。"))
                .foregroundStyle(.secondary)

            if !coordinator.enabled {
                Text(L10n.string("等待列表已保留。重新开启后仅监测新发生的额度中断。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if coordinator.storageFailed {
                Text(L10n.string("本地监测记录无法读取或保存，CLI 自动恢复已暂停。请检查磁盘与文件权限后重启 AgentMeter。"))
                    .foregroundStyle(.red)
            }
            HStack {
                Button(L10n.string("重新检查")) {
                    Task { await coordinator.recheck() }
                }
                .disabled(coordinator.isBusy || !coordinator.enabled || coordinator.storageFailed)
                if coordinator.isBusy {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if let checked = coordinator.lastCheckedAt {
                    Text(L10n.format("上次检查：%@", checked.formatted(date: .omitted, time: .shortened)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if coordinator.enabled, coordinator.lastCheckedAt != nil, !coordinator.directoryAvailable {
                Text(L10n.string("未找到 ~/.gemini/antigravity-cli/brain 目录或无法读取。"))
                    .font(.caption)
            }
            if coordinator.scanIncomplete {
                Text(L10n.string("部分记录尚未读取或无法识别，将在后续刷新时继续检查。"))
                    .font(.caption)
            }
            if coordinator.notificationPermissionDenied {
                Text(L10n.string("系统通知未开启，恢复结果仍会保留在此列表。"))
                    .font(.caption)
            }
            Button(L10n.string("系统通知设置")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
            .font(.caption)
        }
        .alert(L10n.string("开启 Antigravity CLI 自动恢复？"), isPresented: $showingIntroduction) {
            Button(L10n.string("开启自动恢复")) { coordinator.setEnabled(true) }
            Button(L10n.string("取消"), role: .cancel) {}
        } message: {
            Text(L10n.string("仅处理开启后新检测到的 CLI 额度中断，不影响 Antigravity 桌面版 App。每次中断只尝试启动一次恢复；结果待确认时不会自动重试。"))
        }

        Section(L10n.string("待恢复 CLI 会话")) {
            if coordinator.pending.isEmpty {
                Text(L10n.string("暂无待恢复的 CLI 会话。开启后会在此显示新检测到的额度中断。"))
                    .foregroundStyle(.secondary)
            }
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
                        Text(L10n.format("步骤 %d", candidate.failedStepIndex))
                            .font(.caption)
                            .foregroundStyle(.secondary)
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
                        Button(L10n.string("手动恢复…")) {
                            manualCandidate = candidate
                        }
                        .disabled(coordinator.isBusy || coordinator.sourceForCandidate(candidate) == nil)
                        Button(L10n.string("取消恢复")) {
                            coordinator.cancel(id: candidate.id)
                        }
                        .disabled(coordinator.isSending)
                    }
                }
                .padding(.vertical, 4)
            }
            if let error = coordinator.manualError, !error.isEmpty {
                Text(error)
                    .foregroundStyle(.orange)
            }
        }
        .alert(L10n.string("立即启动此 CLI 会话恢复？"), isPresented: Binding(
            get: { manualCandidate != nil },
            set: { if !$0 { manualCandidate = nil } }
        ), presenting: manualCandidate) { candidate in
            Button(L10n.string("启动恢复")) {
                Task { await coordinator.sendManually(candidate: candidate) }
            }
            Button(L10n.string("取消"), role: .cancel) {}
        } message: { candidate in
            Text(L10n.format("将执行一次 agy -p \"继续\" --conversation %@。请确认额度已恢复且该会话未在终端中打开。", String(candidate.conversationID.prefix(8))))
        }

        if !coordinator.recentAttempts.isEmpty || coordinator.historyWarning {
            Section(L10n.string("最近恢复记录")) {
                ForEach(coordinator.recentAttempts) { record in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.conversationID)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Text(attemptStateText(record.state))
                            .font(.callout)
                        Text(record.modifiedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                if coordinator.historyWarning {
                    Text(L10n.string("部分尝试记录不可读或超出读取上限；原记录仍保留以阻止重复启动。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func attemptStateText(_ state: String) -> String {
        switch state {
        case "observed":
            return L10n.string("已观察到会话继续运行")
        case "submitted":
            return L10n.string("已启动；执行状态请查看原会话")
        default:
            return L10n.string("尝试结果待确认；不会自动重试")
        }
    }
}
