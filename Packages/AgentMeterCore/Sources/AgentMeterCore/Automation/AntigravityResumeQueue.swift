import Foundation

public struct AntigravityResumeCandidate: Codable, Equatable, Sendable, Identifiable {
    public enum State: String, Codable, Sendable {
        case pending, cancelled, superseded, attempting, submitted, observed, failed, uncertain
    }

    public let conversationID: String
    public let failedStepIndex: Int
    public let detectedAt: Date
    public let projectName: String?
    public let workspacePath: String?
    public let modelName: String?
    public fileprivate(set) var state: State = .pending

    /// Length-prefixed identity avoids delimiter collisions and excludes reset timestamps.
    public var id: String { "\(conversationID.utf8.count):\(conversationID)#\(failedStepIndex)" }

    public init(
        conversationID: String,
        failedStepIndex: Int,
        detectedAt: Date,
        projectName: String? = nil,
        workspacePath: String? = nil,
        modelName: String? = nil
    ) {
        self.conversationID = conversationID
        self.failedStepIndex = failedStepIndex
        self.detectedAt = detectedAt
        self.projectName = projectName
        self.workspacePath = workspacePath
        self.modelName = modelName
    }
}

public struct AntigravityResumeQueue: Codable, Equatable, Sendable {
    public private(set) var candidates: [AntigravityResumeCandidate] = []
    private var lastActivityByConversation: [String: Date] = [:]

    public init() {}

    public var latestPending: AntigravityResumeCandidate? {
        candidates.filter { $0.state == .pending }.max {
            if $0.detectedAt != $1.detectedAt { return $0.detectedAt < $1.detectedAt }
            if $0.failedStepIndex != $1.failedStepIndex { return $0.failedStepIndex < $1.failedStepIndex }
            return $0.id < $1.id
        }
    }

    public var pendingInOrder: [AntigravityResumeCandidate] {
        candidates.filter { $0.state == .pending }.sorted {
            if $0.detectedAt != $1.detectedAt { return $0.detectedAt < $1.detectedAt }
            if $0.failedStepIndex != $1.failedStepIndex { return $0.failedStepIndex < $1.failedStepIndex }
            return $0.id < $1.id
        }
    }

    public mutating func insert(_ candidate: AntigravityResumeCandidate) {
        guard !candidate.conversationID.isEmpty,
              candidate.failedStepIndex >= 0,
              lastActivityByConversation[candidate.conversationID].map({ candidate.detectedAt <= $0 }) != true,
              !candidates.contains(where: { $0.id == candidate.id }) else { return }

        var incoming = candidate
        let newerExists = candidates.contains {
            $0.conversationID == candidate.conversationID && (
                $0.detectedAt > candidate.detectedAt
                || ($0.detectedAt == candidate.detectedAt && $0.failedStepIndex > candidate.failedStepIndex)
                || ($0.detectedAt == candidate.detectedAt && $0.failedStepIndex == candidate.failedStepIndex && $0.id > candidate.id)
            )
        }
        if newerExists {
            incoming.state = .superseded
        } else {
            for index in candidates.indices
            where [.pending, .uncertain].contains(candidates[index].state)
                && candidates[index].conversationID == candidate.conversationID {
                candidates[index].state = .superseded
            }
        }
        candidates.append(incoming)
    }

    public mutating func cancel(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id && $0.state == .pending }) else { return }
        candidates[index].state = .cancelled
    }

    public mutating func cancelPending() {
        for index in candidates.indices where candidates[index].state == .pending {
            candidates[index].state = .cancelled
        }
    }

    public mutating func invalidate(conversationID: String, at: Date) {
        lastActivityByConversation[conversationID] = max(lastActivityByConversation[conversationID] ?? .distantPast, at)
        for index in candidates.indices
        where candidates[index].conversationID == conversationID
            && candidates[index].detectedAt <= at
            && [.pending, .uncertain].contains(candidates[index].state) {
            candidates[index].state = .superseded
        }
    }

    /// Explicit user-triggered recovery shares the exact same durable single-shot lock.
    @discardableResult
    public mutating func beginManualAttempt(id: String) -> Bool {
        beginLocalAttempt(id: id)
    }

    /// Caller must durably persist this transition before reserving an attempt file or launching `agy`.
    @discardableResult
    public mutating func beginLocalAttempt(id: String) -> Bool {
        guard let index = candidates.firstIndex(where: { $0.id == id && $0.state == .pending }),
              !candidates.contains(where: { [.attempting, .submitted].contains($0.state) }) else { return false }
        candidates[index].state = .attempting
        return true
    }

    /// Allowed strictly before the attempt file is reserved or `agy` is launched.
    public mutating func deferUnsentAttempt(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id && $0.state == .attempting }) else { return }
        candidates[index].state = .pending
    }

    public mutating func recordSubmitted(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id && $0.state == .attempting }) else { return }
        candidates[index].state = .submitted
    }

    public mutating func recordObserved(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id && $0.state == .submitted }) else { return }
        candidates[index].state = .observed
    }

    /// A launch may have progressed even if confirmation was lost. Never auto-retry `.uncertain`.
    public mutating func recordUncertain(id: String) {
        guard let index = candidates.firstIndex(where: {
            $0.id == id && [.attempting, .submitted].contains($0.state)
        }) else { return }
        candidates[index].state = .uncertain
    }

    /// Only for failures strictly before launching `agy`, or cancellation prior to launch.
    public mutating func recordNotSent(id: String) {
        guard let index = candidates.firstIndex(where: { $0.id == id && $0.state == .attempting }) else { return }
        candidates[index].state = .failed
    }

    public mutating func recoverAfterRestart() {
        for index in candidates.indices where [.attempting, .submitted].contains(candidates[index].state) {
            candidates[index].state = .uncertain
        }
        let conversationIDs = Set(candidates.map(\.conversationID))
        for conversationID in conversationIDs {
            let active = candidates.indices.filter {
                candidates[$0].conversationID == conversationID
                    && [.pending, .uncertain].contains(candidates[$0].state)
            }
            guard let newest = active.max(by: {
                let lhs = candidates[$0], rhs = candidates[$1]
                if lhs.detectedAt != rhs.detectedAt { return lhs.detectedAt < rhs.detectedAt }
                if lhs.failedStepIndex != rhs.failedStepIndex { return lhs.failedStepIndex < rhs.failedStepIndex }
                return lhs.id < rhs.id
            }) else { continue }
            for index in active where index != newest {
                candidates[index].state = .superseded
            }
        }
    }
}
