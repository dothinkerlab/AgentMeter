import Foundation
import AgentMeterCore

extension AntigravityResumeBlockReason {
    var message: String {
        switch self {
        case .cliUnavailable:
            return L10n.string("未找到支持 --conversation 的 Antigravity CLI（agy），请安装或更新后重新检查。")
        case .signInRequired:
            return L10n.string("请在终端运行 agy 并登录个人 Google 账号，然后重新检查。")
        case .settingsBlocked:
            return L10n.string("Antigravity CLI 设置阻止了额度查询，请检查 ~/.gemini/antigravity-cli/settings.json。")
        case .quotaUnknown:
            return L10n.string("尚未取得有效的 Antigravity 实时额度，请稍后重新检查。")
        case .modelGroupUnknown:
            return L10n.string("无法将此会话的模型映射到唯一额度组，已阻止自动恢复。")
        case .sessionIndexUnavailable:
            return L10n.string("无法读取 Antigravity CLI 会话索引，已暂停自动恢复。")
        case .sessionArchived:
            return L10n.string("原会话已归档，不会自动恢复。")
        case .sessionSubagent:
            return L10n.string("仅自动恢复顶层 CLI 会话，已跳过子代理会话。")
        case .sessionActive:
            return L10n.string("原会话当前正在运行，已跳过自动恢复。")
        case .sessionLocked:
            return L10n.string("原 CLI 会话仍在终端占用中，请在关闭或释放后重新检查。")
        case .sessionChanged:
            return L10n.string("原会话状态已变化，不再停留在额度中断步骤。")
        case .workspaceUnavailable:
            return L10n.string("找不到原会话的工作区目录，无法自动恢复。")
        case .sourceUnavailable:
            return L10n.string("无法读取该会话的本地 transcript 记录，请重新检查。")
        case .previousAttempt:
            return L10n.string("此中断步骤已有尝试记录，已阻止重复启动。")
        }
    }
}

enum AntigravityResumeCheck: Equatable {
    case checking
    case blocked(AntigravityResumeBlockReason)
    case waiting(Date?)
}
