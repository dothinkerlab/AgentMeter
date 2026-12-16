import Foundation

/// Fresh quota evidence fetched strictly for Antigravity CLI auto-resume gating.
public struct AntigravityResumeQuota: Sendable, Equatable {
    public struct Bucket: Sendable, Equatable {
        public let id: String
        public let name: String
        public let window: String?
        public let remainingFraction: Double
        public let resetsAt: Date?

        public init(
            id: String,
            name: String,
            window: String? = nil,
            remainingFraction: Double,
            resetsAt: Date? = nil
        ) {
            self.id = id
            self.name = name
            self.window = window
            self.remainingFraction = remainingFraction
            self.resetsAt = resetsAt
        }
    }

    public struct Group: Sendable, Equatable {
        public let name: String
        public let description: String?
        public let buckets: [Bucket]

        public init(name: String, description: String? = nil, buckets: [Bucket]) {
            self.name = name
            self.description = description
            self.buckets = buckets
        }
    }

    public let observedAt: Date
    public let groups: [Group]

    public init(observedAt: Date, groups: [Group]) {
        self.observedAt = observedAt
        self.groups = groups
    }
}

public struct AntigravityResumeSessionEvidence: Sendable, Equatable {
    public let conversationID: String
    public let latestStepIndex: Int
    public let isIdle: Bool
    public let isArchived: Bool
    public let isTopLevel: Bool
    public let isUnlocked: Bool
    public let observedAt: Date

    public init(
        conversationID: String,
        latestStepIndex: Int,
        isIdle: Bool,
        isArchived: Bool,
        isTopLevel: Bool,
        isUnlocked: Bool,
        observedAt: Date
    ) {
        self.conversationID = conversationID
        self.latestStepIndex = latestStepIndex
        self.isIdle = isIdle
        self.isArchived = isArchived
        self.isTopLevel = isTopLevel
        self.isUnlocked = isUnlocked
        self.observedAt = observedAt
    }
}

public enum AntigravityResumeBlockReason: String, Codable, Equatable, Sendable {
    case cliUnavailable
    case signInRequired
    case settingsBlocked
    case quotaUnknown
    case modelGroupUnknown
    case sessionIndexUnavailable
    case sessionArchived
    case sessionSubagent
    case sessionActive
    case sessionLocked
    case sessionChanged
    case workspaceUnavailable
    case sourceUnavailable
    case previousAttempt
}

public enum AntigravityResumeDecision: Equatable, Sendable {
    case blocked(AntigravityResumeBlockReason)
    case waiting(until: Date?)
    case ready(groupName: String)
}

public enum AntigravityResumePolicy {
    private static let effortSuffixes = ["-none", "-low", "-medium", "-high", "-xhigh", "-max"]
    private static let thirdPartyTokens = ["claude", "opus", "sonnet", "haiku", "gpt", "o1", "o3", "o4"]

    public static func evaluate(
        _ candidate: AntigravityResumeCandidate,
        quota: AntigravityResumeQuota?,
        session: AntigravityResumeSessionEvidence?,
        now: Date
    ) -> AntigravityResumeDecision {
        guard candidate.state == .pending else {
            return .blocked(.sessionChanged)
        }

        guard let session,
              session.conversationID == candidate.conversationID,
              session.observedAt >= candidate.detectedAt,
              (0...15).contains(now.timeIntervalSince(session.observedAt)) else {
            return .blocked(.sessionIndexUnavailable)
        }
        guard session.isTopLevel else { return .blocked(.sessionSubagent) }
        guard !session.isArchived else { return .blocked(.sessionArchived) }
        guard session.isUnlocked else { return .blocked(.sessionLocked) }
        guard session.isIdle else { return .blocked(.sessionActive) }
        guard session.latestStepIndex == candidate.failedStepIndex else {
            return .blocked(.sessionChanged)
        }

        guard let quota,
              !quota.groups.isEmpty,
              quota.observedAt >= candidate.detectedAt,
              (0...60).contains(now.timeIntervalSince(quota.observedAt)),
              quota.groups.allSatisfy({ group in
                  group.buckets.allSatisfy {
                      !$0.id.isEmpty && $0.remainingFraction.isFinite && (0...1).contains($0.remainingFraction)
                  }
              }) else {
            return .blocked(.quotaUnknown)
        }

        guard let group = resolveGroup(modelName: candidate.modelName, in: quota.groups),
              !group.buckets.isEmpty else {
            return .blocked(.modelGroupUnknown)
        }

        let blocking = group.buckets.filter { $0.remainingFraction <= 0 }
        if !blocking.isEmpty {
            let resets = blocking.compactMap(\.resetsAt)
            guard resets.count == blocking.count, let latestReset = resets.max() else {
                return .waiting(until: nil)
            }
            return .waiting(until: latestReset > now ? latestReset.addingTimeInterval(20) : nil)
        }

        // Reject stale low-quota windows whose reset timestamp has already passed.
        let hasExpiredLowBucket = group.buckets.contains { bucket in
            guard let reset = bucket.resetsAt else { return false }
            return reset <= now && bucket.remainingFraction < 0.05
        }
        guard !hasExpiredLowBucket else {
            return .blocked(.quotaUnknown)
        }

        return .ready(groupName: group.name)
    }

    public static func resolveGroup(
        modelName: String?,
        in groups: [AntigravityResumeQuota.Group]
    ) -> AntigravityResumeQuota.Group? {
        guard !groups.isEmpty else { return nil }
        if groups.count == 1 {
            return groups[0].buckets.isEmpty ? nil : groups[0]
        }

        guard let rawModel = modelName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawModel.isEmpty else {
            return nil
        }

        let strippedModel = stripEffortSuffix(rawModel.lowercased())
        let normalizedModel = normalizeText(strippedModel)
        guard !normalizedModel.isEmpty else { return nil }

        // Priority 1: unique match against group.description.
        let descriptionMatches = groups.filter { group in
            guard let description = group.description else { return false }
            let normalizedDescription = normalizeText(description)
            return !normalizedDescription.isEmpty && containsPhrase(normalizedModel, in: normalizedDescription)
        }
        if descriptionMatches.count == 1 {
            return descriptionMatches[0].buckets.isEmpty ? nil : descriptionMatches[0]
        }
        if descriptionMatches.count > 1 {
            return nil
        }

        // Priority 2: family fallback when description omits a newer variant.
        let modelTokens = normalizedModel.split(separator: " ").map(String.init)
        let isGeminiFamily = modelTokens.contains("gemini") || modelTokens.contains("orchestrator")
        let isThirdPartyFamily = modelTokens.contains(where: { thirdPartyTokens.contains($0) })

        if isGeminiFamily && isThirdPartyFamily {
            return nil
        }
        if isGeminiFamily {
            let matches = groups.filter { $0.name.localizedCaseInsensitiveContains("gemini") }
            return matches.count == 1 && !matches[0].buckets.isEmpty ? matches[0] : nil
        }
        if isThirdPartyFamily {
            let matches = groups.filter {
                $0.name.localizedCaseInsensitiveContains("claude")
                    || $0.name.localizedCaseInsensitiveContains("gpt")
            }
            return matches.count == 1 && !matches[0].buckets.isEmpty ? matches[0] : nil
        }

        return nil
    }

    private static func stripEffortSuffix(_ value: String) -> String {
        for suffix in effortSuffixes where value.hasSuffix(suffix) {
            let trimmed = String(value.dropLast(suffix.count))
            if !trimmed.isEmpty { return trimmed }
        }
        return value
    }

    private static func normalizeText(_ value: String) -> String {
        value
            .lowercased()
            .split(whereSeparator: { !($0.isASCII && ($0.isLetter || $0.isNumber)) })
            .map(String.init)
            .joined(separator: " ")
    }

    private static func containsPhrase(_ phrase: String, in haystack: String) -> Bool {
        let paddedPhrase = " " + phrase + " "
        let paddedHaystack = " " + haystack + " "
        return paddedHaystack.contains(paddedPhrase)
    }
}
