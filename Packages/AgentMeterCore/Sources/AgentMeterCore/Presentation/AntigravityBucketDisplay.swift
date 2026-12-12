import Foundation

/// Presentation-only ordering and label normalization for Antigravity quota buckets.
/// Never mutates stored CloudKit records or raw `QuotaWindow.antigravityBucket` values.
public enum AntigravityBucketDisplay {
    public static func isFiveHour(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.hasPrefix("5")
            || normalized.hasPrefix("five")
            || normalized.contains("5-hour")
            || normalized.contains("5 hour")
            || normalized.contains("five-hour")
            || normalized.contains("five hour")
            || normalized.contains("5 小时")
            || normalized.contains("5小时")
    }

    public static func isWeekly(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.contains("week") || normalized.contains("周")
    }

    /// Preserves model group encounter order; within each group puts 5H first, Weekly second, others after (stable).
    public static func ordered(_ windows: [QuotaWindow]) -> [QuotaWindow] {
        var groupOrder: [String] = []
        var grouped: [String: [QuotaWindow]] = [:]
        for window in windows {
            let group = window.antigravityBucket?.group ?? ""
            if grouped[group] == nil { groupOrder.append(group) }
            grouped[group, default: []].append(window)
        }
        return groupOrder.flatMap { group in
            (grouped[group] ?? []).enumerated().sorted { lhs, rhs in
                let lRank = rank(lhs.element)
                let rRank = rank(rhs.element)
                return lRank != rRank ? lRank < rRank : lhs.offset < rhs.offset
            }.map(\.element)
        }
    }

    public static func displayLabel(for rawLabel: String) -> String {
        if isFiveHour(rawLabel) { return "5H" }
        if isWeekly(rawLabel) { return "Weekly" }
        return rawLabel
    }

    public static func displayLabel(for window: QuotaWindow) -> String {
        if let bucket = window.antigravityBucket {
            return displayLabel(for: bucket.label)
        }
        return QuotaWindowLabel.string(for: window.kind, style: .full)
    }

    public static func denseBucketSuffix(for rawLabel: String) -> String {
        if isFiveHour(rawLabel) { return "5H" }
        if isWeekly(rawLabel) { return "W" }
        return rawLabel
    }

    public static func denseBucketSuffix(for window: QuotaWindow) -> String {
        let raw = window.antigravityBucket?.label ?? QuotaWindowLabel.string(for: window.kind, style: .compactAbbrev)
        return denseBucketSuffix(for: raw)
    }

    private static func rank(_ window: QuotaWindow) -> Int {
        if window.kind == .fiveHour { return 0 }
        let raw = window.antigravityBucket?.label ?? QuotaWindowLabel.string(for: window.kind, style: .full)
        if isFiveHour(raw) { return 0 }
        if isWeekly(raw) { return 1 }
        return 2
    }
}
