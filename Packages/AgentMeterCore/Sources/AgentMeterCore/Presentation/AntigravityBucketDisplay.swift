import Foundation

/// Presentation-only ordering and label normalization for Antigravity quota buckets.
/// Never mutates stored CloudKit records or raw `QuotaWindow.antigravityBucket` values.
public enum AntigravityBucketDisplay {
    private static func asciiTokens(in normalized: String) -> [String] {
        normalized
            .split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
            .map(String.init)
    }

    public static func isFiveHour(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.contains("5小时") || normalized.contains("5 小时") || normalized.contains("五小时") {
            return true
        }
        let tokens = asciiTokens(in: normalized)
        if tokens.contains(where: { ["5h", "5hr", "5hrs", "5hour", "5hours", "fivehour", "fivehours"].contains($0) }) {
            return true
        }
        if tokens.count >= 2 {
            for index in 0..<(tokens.count - 1) {
                let first = tokens[index]
                let second = tokens[index + 1]
                if (first == "5" || first == "five") && ["h", "hr", "hrs", "hour", "hours"].contains(second) {
                    return true
                }
            }
        }
        return false
    }

    public static func isWeekly(_ label: String) -> Bool {
        let normalized = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.contains("week") || normalized.contains("周") {
            return true
        }
        let tokens = asciiTokens(in: normalized)
        if tokens.contains(where: { ["7d", "1w", "7day", "7days"].contains($0) }) {
            return true
        }
        if tokens.count >= 2 {
            for index in 0..<(tokens.count - 1) {
                let first = tokens[index]
                let second = tokens[index + 1]
                if (first == "7" || first == "seven") && ["day", "days"].contains(second) {
                    return true
                }
            }
        }
        return false
    }

    public static func bucketRank(label: String, id: String? = nil, window: String? = nil) -> Int {
        for candidate in [label, window, id].compactMap({ $0 }) where !candidate.isEmpty {
            if isFiveHour(candidate) { return 0 }
            if isWeekly(candidate) { return 1 }
        }
        return 2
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

    public static func displayLabel(for rawLabel: String, id: String? = nil, window: String? = nil) -> String {
        switch bucketRank(label: rawLabel, id: id, window: window) {
        case 0: return "5H"
        case 1: return "Weekly"
        default: return rawLabel
        }
    }

    public static func displayLabel(for window: QuotaWindow) -> String {
        if let bucket = window.antigravityBucket {
            return displayLabel(for: bucket.label, id: bucket.id)
        }
        return QuotaWindowLabel.string(for: window.kind, style: .full)
    }

    public static func denseBucketSuffix(for rawLabel: String, id: String? = nil, window: String? = nil) -> String {
        switch bucketRank(label: rawLabel, id: id, window: window) {
        case 0: return "5H"
        case 1: return "W"
        default: return rawLabel
        }
    }

    public static func denseBucketSuffix(for window: QuotaWindow) -> String {
        let raw = window.antigravityBucket?.label ?? QuotaWindowLabel.string(for: window.kind, style: .compactAbbrev)
        return denseBucketSuffix(for: raw, id: window.antigravityBucket?.id)
    }

    public static func shortGroupName(for rawGroup: String) -> String {
        let trimmed = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var result = trimmed
        for suffix in [" models", " model"] where result.lowercased().hasSuffix(suffix) {
            let candidate = String(result.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty {
                result = candidate
                break
            }
        }
        result = result.replacingOccurrences(of: " and ", with: "/", options: .caseInsensitive)
        result = result.replacingOccurrences(of: " & ", with: "/")
        return result
    }

    public static func compactResetText(for resetsAt: Date?, now: Date = Date()) -> String {
        guard let resetsAt else { return "—" }
        guard resetsAt.timeIntervalSince(now) > 0 else { return L10n.string("已重置") }
        return QuotaDurationFormat.short(until: resetsAt, now: now)
    }

    private static func rank(_ window: QuotaWindow) -> Int {
        if window.kind == .fiveHour { return 0 }
        if window.kind == .sevenDay || window.kind == .weekly { return 1 }
        if let bucket = window.antigravityBucket {
            return bucketRank(label: bucket.label, id: bucket.id)
        }
        return bucketRank(label: QuotaWindowLabel.string(for: window.kind, style: .full))
    }
}
