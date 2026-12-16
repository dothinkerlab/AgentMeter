import Foundation

/// A local notification candidate for the moment a low-quota 5h window resets.
///
/// The candidate is derived only from fresh quota snapshots. Platform targets turn it
/// into a local notification; Core deliberately stays independent of notification APIs.
public struct FiveHourResetAlertCandidate: Sendable, Equatable {
    public let tool: ToolKind
    public let usedPercent: Double
    public let remainingPercent: Double
    public let resetsAt: Date
    public let snapshotUpdatedAt: Date
    public let bucketID: String?
    public let groupName: String?

    public init(
        tool: ToolKind,
        usedPercent: Double,
        remainingPercent: Double,
        resetsAt: Date,
        snapshotUpdatedAt: Date,
        bucketID: String? = nil,
        groupName: String? = nil
    ) {
        self.tool = tool
        self.usedPercent = usedPercent
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.snapshotUpdatedAt = snapshotUpdatedAt
        self.bucketID = bucketID
        self.groupName = groupName
    }

    public var identifier: String {
        Self.identifier(tool: tool, bucketID: bucketID, resetsAt: resetsAt)
    }

    public static func identifier(tool: ToolKind, resetsAt: Date) -> String {
        let seconds = Int(resetsAt.timeIntervalSince1970.rounded())
        return "agentmeter.reset.fiveHour.\(tool.rawValue).\(seconds)"
    }

    public static func identifier(tool: ToolKind, bucketID: String?, resetsAt: Date) -> String {
        guard let bucketID, !bucketID.isEmpty else {
            return identifier(tool: tool, resetsAt: resetsAt)
        }
        let seconds = Int(resetsAt.timeIntervalSince1970.rounded())
        return "agentmeter.reset.fiveHour.\(tool.rawValue).\(bucketID).\(seconds)"
    }
}

public struct FiveHourResetAlertReconciliationPlan: Sendable, Equatable {
    public let identifiersToCancel: Set<String>
    public let candidatesToSchedule: [FiveHourResetAlertCandidate]

    public init(
        identifiersToCancel: Set<String>,
        candidatesToSchedule: [FiveHourResetAlertCandidate]
    ) {
        self.identifiersToCancel = identifiersToCancel
        self.candidatesToSchedule = candidatesToSchedule
    }
}

public enum FiveHourResetAlertReconciler {
    public static func plan(
        candidates: [FiveHourResetAlertCandidate],
        pendingIdentifiers: Set<String>
    ) -> FiveHourResetAlertReconciliationPlan {
        let desiredIdentifiers = Set(candidates.map(\.identifier))
        return FiveHourResetAlertReconciliationPlan(
            identifiersToCancel: pendingIdentifiers.subtracting(desiredIdentifiers),
            candidatesToSchedule: candidates.filter {
                !pendingIdentifiers.contains($0.identifier)
            }
        )
    }
}

public enum FiveHourResetAlertPlanner {
    private static let remainingPercentThreshold = 10.0

    /// Returns reset-time alert candidates for fresh snapshots whose 5h window has
    /// strictly less than 10% remaining.
    ///
    /// A candidate fires at `resetsAt`, not at depletion time. Existing identifiers are
    /// accepted so callers can avoid work for notifications they already scheduled.
    public static func candidates(
        from snapshots: [QuotaSnapshot],
        now: Date = Date(),
        existingIdentifiers: Set<String> = []
    ) -> [FiveHourResetAlertCandidate] {
        snapshots.flatMap {
            candidates(from: $0, now: now, existingIdentifiers: existingIdentifiers)
        }
    }

    public static func candidates(
        from snapshot: QuotaSnapshot,
        now: Date = Date(),
        existingIdentifiers: Set<String> = []
    ) -> [FiveHourResetAlertCandidate] {
        if snapshot.tool == .antigravity {
            return antigravityCandidates(
                from: snapshot,
                now: now,
                existingIdentifiers: existingIdentifiers
            )
        }
        return fiveHourCandidate(
            from: snapshot,
            now: now,
            existingIdentifiers: existingIdentifiers
        ).map { [$0] } ?? []
    }

    public static func candidate(
        from snapshot: QuotaSnapshot,
        now: Date = Date(),
        existingIdentifiers: Set<String> = []
    ) -> FiveHourResetAlertCandidate? {
        candidates(
            from: snapshot,
            now: now,
            existingIdentifiers: existingIdentifiers
        ).first
    }

    private static func fiveHourCandidate(
        from snapshot: QuotaSnapshot,
        now: Date,
        existingIdentifiers: Set<String>
    ) -> FiveHourResetAlertCandidate? {
        guard snapshot.confidence == .fresh else { return nil }
        guard let window = snapshot.window(.fiveHour) else { return nil }
        guard window.remainingPercent < remainingPercentThreshold else { return nil }
        guard let resetsAt = window.resetsAt, resetsAt > now else { return nil }

        let candidate = FiveHourResetAlertCandidate(
            tool: snapshot.tool,
            usedPercent: window.usedPercent,
            remainingPercent: window.remainingPercent,
            resetsAt: resetsAt,
            snapshotUpdatedAt: snapshot.updatedAt
        )
        return existingIdentifiers.contains(candidate.identifier) ? nil : candidate
    }

    private static func antigravityCandidates(
        from snapshot: QuotaSnapshot,
        now: Date,
        existingIdentifiers: Set<String>
    ) -> [FiveHourResetAlertCandidate] {
        guard snapshot.confidence == .fresh else { return [] }

        var groupOrder: [String] = []
        var grouped: [String: [QuotaWindow]] = [:]
        for window in snapshot.windows {
            let group = window.antigravityBucket?.group ?? ""
            if grouped[group] == nil {
                groupOrder.append(group)
            }
            grouped[group, default: []].append(window)
        }

        var results: [FiveHourResetAlertCandidate] = []
        for group in groupOrder {
            let windows = grouped[group] ?? []
            let weeklyWindows = windows.filter { window in
                guard let bucket = window.antigravityBucket else { return false }
                return AntigravityBucketDisplay.bucketRank(label: bucket.label, id: bucket.id) == 1
            }
            let fiveHourWindows = windows.filter { window in
                guard let bucket = window.antigravityBucket else { return false }
                return AntigravityBucketDisplay.bucketRank(label: bucket.label, id: bucket.id) == 0
            }

            let shortGroup = AntigravityBucketDisplay.shortGroupName(for: group)
            for window in fiveHourWindows {
                guard let bucket = window.antigravityBucket else { continue }
                guard window.remainingPercent < remainingPercentThreshold else { continue }
                guard let resetsAt = window.resetsAt, resetsAt > now else { continue }

                // Skip the 5H reset alert when the group's weekly cap is also exhausted
                // and will not reset by the time the 5H window recovers.
                let blockedByWeeklyCap = weeklyWindows.contains { weekly in
                    guard weekly.remainingPercent <= 0 else { return false }
                    guard let weeklyReset = weekly.resetsAt else { return true }
                    return weeklyReset > resetsAt
                }
                guard !blockedByWeeklyCap else { continue }

                let candidate = FiveHourResetAlertCandidate(
                    tool: .antigravity,
                    usedPercent: window.usedPercent,
                    remainingPercent: window.remainingPercent,
                    resetsAt: resetsAt,
                    snapshotUpdatedAt: snapshot.updatedAt,
                    bucketID: bucket.id,
                    groupName: shortGroup.isEmpty ? nil : shortGroup
                )
                if !existingIdentifiers.contains(candidate.identifier) {
                    results.append(candidate)
                }
            }
        }
        return results
    }
}
