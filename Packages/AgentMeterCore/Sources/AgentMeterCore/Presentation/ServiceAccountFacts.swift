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
                ForEach(Array(account.windows.enumerated()), id: \.offset) { _, window in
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
