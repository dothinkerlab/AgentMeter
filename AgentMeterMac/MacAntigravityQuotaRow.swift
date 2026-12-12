import AgentMeterCore
import SwiftUI

extension MacAntigravityFailure {
    var message: String {
        switch self {
        case .missingCLI:
            L10n.string("未找到独立 Antigravity CLI。请先安装 agy。")
        case .unsupportedCLI:
            L10n.string("请安装或更新独立 Antigravity CLI（v1.1.11 或更新版本）。")
        case .signInRequired:
            L10n.string("请在终端运行 agy 并登录个人 Google 账号，然后重新检测。")
        case .slashCommandsDisabled:
            L10n.string("Antigravity CLI 已禁用斜杠命令。请将 disableSlashCommands 设为 false 后重试。")
        case .unverifiedSettings:
            L10n.string("无法确认 Antigravity CLI 的设置。请检查 ~/.gemini/antigravity-cli/settings.json 后重试。")
        case .timedOut:
            L10n.string("Antigravity 额度查询超时。请检查网络后重试。")
        case .commandFailed:
            L10n.string("Antigravity 额度查询失败。请在 agy 中确认 /usage 可用后重试。")
        case .invalidReport:
            L10n.string("Antigravity CLI 未返回可用额度。请检查登录账号及 CLI 版本。")
        }
    }
}

struct MacAntigravityQuotaRow: View {
    let quota: MacAntigravityQuota?
    let failure: MacAntigravityFailure?
    let checking: Bool
    let ageText: String?
    var now: Date? = nil

    private var rowBrand: Brand { brand(for: .antigravity) }

    var body: some View {
        if let now {
            rowContent(at: now)
        } else {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                rowContent(at: context.date)
            }
        }
    }

    private func rowContent(at referenceDate: Date) -> some View {
        let stale = isStale(at: referenceDate)
        return HStack(spacing: 0) {
            Rectangle()
                .fill(railColor(stale: stale))
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 0) {
                headerLine(stale: stale)

                if let failure {
                    warningBox(
                        failure.message,
                        icon: failure == .signInRequired ? "lock" : "exclamationmark.triangle"
                    )
                    .padding(.top, 9)
                } else if quota == nil {
                    Text(checking ? L10n.string("检测中") : L10n.string("等待首次额度刷新"))
                        .font(.system(size: 11.5))
                        .foregroundColor(Color.secondary)
                        .padding(.top, 9)
                }

                if let quota {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(quota.groups.enumerated()), id: \.offset) { _, group in
                            let groupTitle = AntigravityBucketDisplay.shortGroupName(for: group.name)
                            VStack(alignment: .leading, spacing: 4) {
                                if !groupTitle.isEmpty {
                                    Text(groupTitle)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(Color.secondary)
                                        .lineLimit(1)
                                }
                                VStack(spacing: 5) {
                                    ForEach(Self.orderedBuckets(group.buckets)) { bucket in
                                        bucketRow(bucket, groupTitle: groupTitle, now: referenceDate)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, 10)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.init(top: 11, leading: 16, bottom: 13, trailing: 16))
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func isStale(at referenceDate: Date) -> Bool {
        guard let quota else { return false }
        return failure != nil || referenceDate.timeIntervalSince(quota.updatedAt) > AppModel.staleThreshold
    }

    private func railColor(stale: Bool) -> Color {
        if stale || failure != nil { return Color.menuStatusWarning }
        if let quota {
            let buckets = quota.groups.flatMap(\.buckets)
            if buckets.contains(where: { $0.remainingFraction <= 0 }) { return Color.menuStatusDanger }
            if buckets.contains(where: { $0.remainingFraction <= 0.10 }) { return Color.menuStatusWarning }
        }
        return rowBrand.accent
    }

    private var staleBadgeText: String {
        switch failure {
        case .signInRequired:
            return L10n.string("需重新登录")
        case .timedOut:
            return L10n.string("刷新失败")
        case .commandFailed:
            return L10n.string("服务暂不可用")
        case .invalidReport:
            return L10n.string("接口变化")
        case .missingCLI, .unsupportedCLI, .slashCommandsDisabled, .unverifiedSettings, nil:
            return L10n.string("数据陈旧")
        }
    }

    private func headerLine(stale: Bool) -> some View {
        HStack(spacing: 9) {
            BrandMark(tool: .antigravity, brand: rowBrand)
            Text("Antigravity")
                .font(.system(size: 14, weight: .bold))
                .tracking(-0.3)
                .foregroundColor(Color.primary)

            Spacer(minLength: 6)

            if stale || failure != nil {
                Text(staleBadgeText)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Color.menuStatusWarning)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.menuStatusWarning.opacity(0.12)))
            } else if quota != nil {
                Circle().fill(Color.menuStatusSuccess).frame(width: 7, height: 7)
                if let ageText {
                    Text(ageText)
                        .font(.system(size: 11))
                        .foregroundColor(Color.menuTertiaryText)
                }
            }
        }
    }

    private func warningBox(_ text: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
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

    static func orderedBuckets(_ buckets: [MacAntigravityQuota.Bucket]) -> [MacAntigravityQuota.Bucket] {
        buckets.enumerated().sorted { lhs, rhs in
            let lRank = AntigravityBucketDisplay.bucketRank(
                label: lhs.element.name,
                id: lhs.element.id,
                window: lhs.element.window
            )
            let rRank = AntigravityBucketDisplay.bucketRank(
                label: rhs.element.name,
                id: rhs.element.id,
                window: rhs.element.window
            )
            return lRank != rRank ? lRank < rRank : lhs.offset < rhs.offset
        }.map(\.element)
    }

    private func bucketRow(_ bucket: MacAntigravityQuota.Bucket, groupTitle: String, now: Date) -> some View {
        let remainingPercent = max(0, min(100, bucket.remainingFraction * 100))
        let appearance = WindowLineAppearance(remaining: remainingPercent, brand: rowBrand)
        let label = AntigravityBucketDisplay.displayLabel(for: bucket.name, id: bucket.id, window: bucket.window)
        let resetText = AntigravityBucketDisplay.compactResetText(for: bucket.resetsAt, now: now)
        let fullReset = fullResetText(bucket.resetsAt)
        let accessibilityTitle = [groupTitle, label].filter { !$0.isEmpty }.joined(separator: " ")

        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundColor(Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 44, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(appearance.track)
                    Capsule().fill(appearance.fill)
                        .frame(width: geo.size.width * max(0, min(1, remainingPercent / 100)))
                }
            }
            .frame(height: 6)

            Text("\(Int(remainingPercent.rounded()))%")
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundColor(appearance.pctColor)
                .lineLimit(1)
                .frame(width: 34, alignment: .trailing)

            Text(resetText)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundColor(Color.menuTertiaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 46, alignment: .trailing)
        }
        .help(fullReset)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityTitle))
        .accessibilityValue(Text("\(Int(remainingPercent.rounded()))% " + L10n.string("剩余") + ", " + fullReset))
    }

    private func fullResetText(_ resetsAt: Date?) -> String {
        resetsAt.map { L10n.format("重置时间：%@", $0.formatted(date: .abbreviated, time: .shortened)) }
            ?? L10n.string("重置时间未知")
    }
}
