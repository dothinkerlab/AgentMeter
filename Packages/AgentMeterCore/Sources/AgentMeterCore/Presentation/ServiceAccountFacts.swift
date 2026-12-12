import SwiftUI

public struct ServiceAccountFacts: View {
    public let account: ServiceAccountDisplay
    private let fixedNow: Date?

    public init(account: ServiceAccountDisplay, now: Date? = nil) {
        self.account = account
        self.fixedNow = now
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(account.name).font(.headline)
            Text(account.providerName + " · " + (account.device == .mac ? "Mac" : "iPhone"))
                .font(.caption).foregroundStyle(.secondary)
            if let timestamp = account.updatedAt, account.confidence != .unknown {
                if account.provider == ToolKind.antigravity.rawValue {
                    if let fixedNow {
                        antigravityFacts(timestamp: timestamp, now: fixedNow)
                    } else {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            antigravityFacts(timestamp: timestamp, now: context.date)
                        }
                    }
                } else {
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
                }
            } else { Text(L10n.string("暂无数据")).font(.caption) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func antigravityFacts(timestamp: Date, now: Date) -> some View {
        let windows = AntigravityBucketDisplay.ordered(account.windows)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(windows.enumerated()), id: \.offset) { index, window in
                let rawGroup = window.antigravityBucket?.group ?? ""
                let prevGroup = index > 0 ? (windows[index - 1].antigravityBucket?.group ?? "") : ""
                if !rawGroup.isEmpty, index == 0 || prevGroup != rawGroup {
                    let groupTitle = AntigravityBucketDisplay.shortGroupName(for: rawGroup)
                    if !groupTitle.isEmpty {
                        Text(groupTitle)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.top, index == 0 ? 2 : 4)
                    }
                }
                antigravityBucketLine(window, group: rawGroup, now: now)
            }
            HStack {
                if account.isStale(at: now) { Text(L10n.string("数据陈旧")) }
                Text(timestamp, style: .relative)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 2)
        }
    }

    private func antigravityBucketLine(_ window: QuotaWindow, group: String, now: Date) -> some View {
        let remaining = max(0, min(100, window.remainingPercent))
        let barColor: Color = remaining <= 0 ? .red : (remaining <= 10 ? .orange : Color(red: 0.26, green: 0.52, blue: 0.96))
        let pctColor: Color = remaining <= 0 ? .red : (remaining <= 10 ? .orange : .primary)
        let label = AntigravityBucketDisplay.displayLabel(for: window)
        let resetText = AntigravityBucketDisplay.compactResetText(for: window.resetsAt, now: now)

        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 44, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(barColor.opacity(0.15))
                    Capsule().fill(barColor)
                        .frame(width: geo.size.width * (remaining / 100))
                }
            }
            .frame(height: 5)

            Text("\(Int(remaining.rounded()))%")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(pctColor)
                .lineLimit(1)
                .frame(width: 34, alignment: .trailing)

            Text(resetText)
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(width: 46, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text([AntigravityBucketDisplay.shortGroupName(for: group), label].filter { !$0.isEmpty }.joined(separator: " ")))
        .accessibilityValue(Text("\(Int(remaining.rounded()))% " + L10n.string("剩余") + ", " + resetText))
    }
}
