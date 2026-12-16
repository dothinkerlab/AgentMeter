import Foundation
import AgentMeterCore

struct AntigravityAppInboxEvent: Codable, Equatable, Sendable {
    let version: Int
    let eventID: String
    let surface: String
    let conversationID: String
    let modelName: String?
    let workspacePaths: [String]?
    let cwd: String?
    let transcriptPath: String?
    let transcriptSize: Int64?
    let transcriptFileID: UInt64?
    let transcriptTailSHA256: String?
    let terminationReason: String
    let quotaExhausted: Bool
    let stoppedAt: TimeInterval
}

struct AntigravityAppOutboxRequest: Codable, Equatable, Sendable {
    let version: Int
    let attemptID: String
    let conversationID: String
    let prompt: String
    let expectedTranscriptPath: String?
    let expectedTranscriptSize: Int64?
    let expectedTranscriptFileID: UInt64?
    let expectedTranscriptTailSHA256: String?
    let createdAt: TimeInterval
    let expiresAt: TimeInterval
    let skipTranscriptCheck: Bool
}

struct AntigravityAppBridgeReceipt: Codable, Equatable, Sendable {
    let version: Int
    let attemptID: String
    let conversationID: String
    let status: String
    let reason: String?
    let exitCode: Int?
    let detail: String?
    let completedAt: TimeInterval
}

struct AntigravityAppResumeCandidate: Codable, Equatable, Sendable, Identifiable {
    let conversationID: String
    let eventID: String
    let detectedAt: Date
    let projectName: String?
    let modelName: String?
    let transcriptPath: String?
    let transcriptSize: Int64?
    let transcriptFileID: UInt64?
    let transcriptTailSHA256: String?
    var state: AntigravityResumeCandidate.State = .pending

    var id: String {
        let sizeToken = transcriptSize.map(String.init) ?? eventID
        return "\(conversationID.utf8.count):\(conversationID)#\(sizeToken)"
    }
}

enum AntigravityAppResumeBlockReason: String, Codable, Equatable, Sendable {
    case bridgeNotInstalled
    case bridgeUnavailable
    case bridgeDegraded
    case cliUnavailable
    case signInRequired
    case settingsBlocked
    case quotaUnknown
    case modelGroupUnknown
    case sessionArchived
    case sessionActive
    case sessionChanged
    case sourceUnavailable
    case previousAttempt
    case sendFailed

    var message: String {
        switch self {
        case .bridgeNotInstalled:
            return L10n.string("尚未安装 Antigravity 桌面版伴生插件。请先点击安装并在 Antigravity 中启用。")
        case .bridgeUnavailable:
            return L10n.string("未检测到伴生 Sidecar 心跳。只需在 Antigravity 插件页启用 AgentMeter Bridge 插件即可自动拉起后台 Sidecar（无需在 Automations 中单独启用）。")
        case .bridgeDegraded:
            return L10n.string("伴生 Sidecar 状态异常（缺少 agentapi 或需要更新）。")
        case .cliUnavailable:
            return L10n.string("未找到支持额度查询的独立 Antigravity CLI（agy）。")
        case .signInRequired:
            return L10n.string("请在终端运行 agy 并登录个人 Google 账号，然后重新检查。")
        case .settingsBlocked:
            return L10n.string("Antigravity CLI 设置阻止了额度查询，请检查 ~/.gemini/antigravity-cli/settings.json。")
        case .quotaUnknown:
            return L10n.string("尚未取得有效的 Antigravity 实时额度，请稍后重新检查。")
        case .modelGroupUnknown:
            return L10n.string("无法将此会话的模型映射到唯一额度组，已阻止自动恢复。")
        case .sessionArchived:
            return L10n.string("原会话已归档，不会自动恢复。")
        case .sessionActive:
            return L10n.string("原会话当前正在运行，已跳过自动恢复。")
        case .sessionChanged:
            return L10n.string("原会话记录已变化，不再停留在额度中断处。")
        case .sourceUnavailable:
            return L10n.string("缺少可校验的会话记录指纹，已阻止自动恢复。")
        case .previousAttempt:
            return L10n.string("此中断已有投递记录，已阻止重复发送。")
        case .sendFailed:
            return L10n.string("伴生 Sidecar 调用 agentapi 发送失败，请查看回执详情。")
        }
    }
}

enum AntigravityAppResumeCheck: Equatable, Sendable {
    case checking
    case blocked(AntigravityAppResumeBlockReason)
    case waiting(Date?)
}
