import SwiftUI

public struct ServiceAccountFacts: View {
    public let account: ServiceAccountDisplay
    public init(account: ServiceAccountDisplay) { self.account = account }
    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(account.name).font(.headline)
            Text(account.providerName + " · " + (account.device == .mac ? "Mac" : "iPhone"))
                .font(.caption).foregroundStyle(.secondary)
            if let timestamp = account.updatedAt, account.confidence != .unknown {
                let windows = account.provider == ToolKind.antigravity.rawValue
                    ? AntigravityBucketDisplay.ordered(account.windows)
                    : account.windows
                ForEach(Array(windows.enumerated()), id: \.offset) { index, window in
                    if let group = window.antigravityBucket?.group, !group.isEmpty,
                       index == 0 || windows[index - 1].antigravityBucket?.group != group {
                        Text(group)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(QuotaWindowLabel.string(for: window, style: .full) + " · " + L10n.string("剩余") + " " + window.remainingPercent.formatted(.number.precision(.fractionLength(0...1))) + "%")
                    if let reset = window.resetsAt { Text(reset, style: .relative).font(.caption) }
                }
                ForEach(Array(account.amounts.enumerated()), id: \.offset) { _, amount in
                    Text(L10n.string(amount.label) + " · " + amount.value + " " + amount.currency)
                }
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    HStack {
                        if account.isStale(at: context.date) { Text(L10n.string("数据陈旧")) }
                        Text(timestamp, style: .relative)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            } else { Text(L10n.string("暂无数据")).font(.caption) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
