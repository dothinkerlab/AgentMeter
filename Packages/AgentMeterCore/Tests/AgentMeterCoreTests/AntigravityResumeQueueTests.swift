import Foundation
import Testing
@testable import AgentMeterCore

struct AntigravityResumeQueueTests {
    private let base = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func insertsAndOrdersPendingCandidatesDeterministically() {
        var queue = AntigravityResumeQueue()
        let first = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 2, detectedAt: base)
        let second = AntigravityResumeCandidate(conversationID: "conv-b", failedStepIndex: 4, detectedAt: base.addingTimeInterval(10))
        queue.insert(second)
        queue.insert(first)

        #expect(queue.pendingInOrder.map(\.id) == [first.id, second.id])
        #expect(queue.latestPending?.id == second.id)
    }

    @Test func rejectsEmptyIDNegativeStepAndDuplicateEntries() {
        var queue = AntigravityResumeQueue()
        queue.insert(AntigravityResumeCandidate(conversationID: "", failedStepIndex: 1, detectedAt: base))
        queue.insert(AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: -1, detectedAt: base))
        let valid = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 3, detectedAt: base)
        queue.insert(valid)
        queue.insert(valid)

        #expect(queue.candidates.count == 1)
    }

    @Test func newerFailureSupersedesOlderPendingOrUncertainForSameConversation() {
        var queue = AntigravityResumeQueue()
        let old = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 2, detectedAt: base)
        queue.insert(old)
        let startedOld = queue.beginLocalAttempt(id: old.id)
        #expect(startedOld)
        queue.recordUncertain(id: old.id)

        let newer = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 5, detectedAt: base.addingTimeInterval(30))
        queue.insert(newer)

        #expect(queue.candidates.first(where: { $0.id == old.id })?.state == .superseded)
        #expect(queue.candidates.first(where: { $0.id == newer.id })?.state == .pending)
    }

    @Test func progressInvalidatesCandidateAndBlocksStaleReinsertion() {
        var queue = AntigravityResumeQueue()
        let candidate = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 2, detectedAt: base)
        queue.insert(candidate)
        queue.invalidate(conversationID: "conv-a", at: base.addingTimeInterval(5))

        #expect(queue.candidates.first?.state == .superseded)
        queue.insert(AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 3, detectedAt: base.addingTimeInterval(4)))
        #expect(queue.candidates.count == 1)
    }

    @Test func singleShotLifecycleEnforcesGlobalLockAndNoRetryFromUncertainOrFailed() {
        var queue = AntigravityResumeQueue()
        let first = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 1, detectedAt: base)
        let second = AntigravityResumeCandidate(conversationID: "conv-b", failedStepIndex: 1, detectedAt: base.addingTimeInterval(1))
        queue.insert(first)
        queue.insert(second)

        let startedFirst = queue.beginLocalAttempt(id: first.id)
        #expect(startedFirst)
        let blockedSecond = queue.beginLocalAttempt(id: second.id)
        #expect(!blockedSecond)
        queue.deferUnsentAttempt(id: first.id)
        #expect(queue.candidates.first(where: { $0.id == first.id })?.state == .pending)

        let restartedFirst = queue.beginLocalAttempt(id: first.id)
        #expect(restartedFirst)
        queue.recordSubmitted(id: first.id)
        let blockedWhileSubmitted = queue.beginLocalAttempt(id: second.id)
        #expect(!blockedWhileSubmitted)
        queue.recordObserved(id: first.id)
        #expect(queue.candidates.first(where: { $0.id == first.id })?.state == .observed)

        let startedSecond = queue.beginManualAttempt(id: second.id)
        #expect(startedSecond)
        queue.recordNotSent(id: second.id)
        #expect(queue.candidates.first(where: { $0.id == second.id })?.state == .failed)
        let retrySecond = queue.beginLocalAttempt(id: second.id)
        #expect(!retrySecond)
    }

    @Test func recoverAfterRestartMovesInFlightToUncertainAndSupersedesOlderActive() {
        var queue = AntigravityResumeQueue()
        let c1 = AntigravityResumeCandidate(conversationID: "conv-a", failedStepIndex: 2, detectedAt: base)
        queue.insert(c1)
        let started = queue.beginLocalAttempt(id: c1.id)
        #expect(started)
        queue.recordSubmitted(id: c1.id)

        queue.recoverAfterRestart()
        #expect(queue.candidates.first?.state == .uncertain)
        let retry = queue.beginLocalAttempt(id: c1.id)
        #expect(!retry)
    }
}
