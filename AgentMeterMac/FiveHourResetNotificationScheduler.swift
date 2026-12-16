import Foundation
import UserNotifications
import AgentMeterCore

protocol FiveHourResetNotificationScheduling {
    func scheduleResetAlerts(for snapshots: [QuotaSnapshot]) async
    func cancelResetAlerts() async
}

struct FiveHourResetNotificationScheduler: FiveHourResetNotificationScheduling {
    private let center = UNUserNotificationCenter.current()

    func scheduleResetAlerts(for snapshots: [QuotaSnapshot]) async {
        guard await requestAuthorizationIfNeeded() else { return }
        let existingIdentifiers = await pendingResetAlertIdentifiers()
        let candidates = FiveHourResetAlertPlanner.candidates(
            from: snapshots
        )
        let plan = FiveHourResetAlertReconciler.plan(
            candidates: candidates,
            pendingIdentifiers: existingIdentifiers
        )
        center.removePendingNotificationRequests(
            withIdentifiers: Array(plan.identifiersToCancel)
        )
        for candidate in plan.candidatesToSchedule {
            await schedule(candidate)
        }
    }

    func cancelResetAlerts() async {
        let identifiers = await pendingResetAlertIdentifiers()
        center.removePendingNotificationRequests(withIdentifiers: Array(identifiers))
    }

    private func requestAuthorizationIfNeeded() async -> Bool {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            do {
                return try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                return false
            }
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    private func pendingResetAlertIdentifiers() async -> Set<String> {
        let requests = await center.pendingNotificationRequests()
        return Set(requests.map(\.identifier).filter {
            $0.hasPrefix("agentmeter.reset.fiveHour.")
        })
    }

    private func schedule(_ candidate: FiveHourResetAlertCandidate) async {
        let interval = candidate.resetsAt.timeIntervalSinceNow
        guard interval > 0 else { return }

        let content = UNMutableNotificationContent()
        if let groupName = candidate.groupName, !groupName.isEmpty {
            content.title = L10n.format("%@（%@）5 小时额度已重置", displayName(for: candidate.tool), groupName)
        } else {
            content.title = L10n.format("%@ 5 小时额度已重置", displayName(for: candidate.tool))
        }
        content.body = L10n.string("现在可以继续使用 5 小时窗口。")
        content.sound = .default
        var userInfo: [String: Any] = [
            "tool": candidate.tool.rawValue,
            "windowKind": WindowKind.fiveHour.rawValue,
            "resetsAt": candidate.resetsAt.timeIntervalSince1970,
            "snapshotUpdatedAt": candidate.snapshotUpdatedAt.timeIntervalSince1970
        ]
        if candidate.tool == .antigravity {
            userInfo["antigravityReset"] = true
        }
        if let bucketID = candidate.bucketID, !bucketID.isEmpty {
            userInfo["bucketID"] = bucketID
        }
        content.userInfo = userInfo

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, interval), repeats: false)
        let request = UNNotificationRequest(
            identifier: candidate.identifier,
            content: content,
            trigger: trigger
        )
        try? await center.add(request)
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
