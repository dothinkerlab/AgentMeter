import Foundation
import Testing
@testable import AgentMeterCore

struct FiveHourResetAlertTests {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    @Test func freshZeroRemainingFiveHourCreatesCandidateAtResetTime() {
        let resetsAt = now.addingTimeInterval(3600)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: resetsAt, kind: .fiveHour)]
        )

        let candidate = FiveHourResetAlertPlanner.candidate(from: snapshot, now: now)

        #expect(candidate?.tool == .claudeCode)
        #expect(candidate?.resetsAt == resetsAt)
        #expect(candidate?.identifier == FiveHourResetAlertCandidate.identifier(tool: .claudeCode, resetsAt: resetsAt))
    }

    @Test func remainingBelowTenPercentCreatesCandidate() {
        let resetsAt = now.addingTimeInterval(3600)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 90.01, resetsAt: resetsAt, kind: .fiveHour)]
        )

        let candidate = FiveHourResetAlertPlanner.candidate(from: snapshot, now: now)

        #expect(abs((candidate?.remainingPercent ?? 0) - 9.99) < 0.0001)
        #expect(candidate?.resetsAt == resetsAt)
    }

    @Test func staleSnapshotDoesNotCreateCandidate() {
        let snapshot = snapshot(
            confidence: .stale,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(3600), kind: .fiveHour)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(from: snapshot, now: now) == nil)
    }

    @Test func unknownSnapshotDoesNotCreateCandidate() {
        let snapshot = snapshot(
            confidence: .unknown,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(3600), kind: .fiveHour)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(from: snapshot, now: now) == nil)
    }

    @Test func missingFiveHourWindowDoesNotCreateCandidate() {
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(3600), kind: .sevenDay)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(from: snapshot, now: now) == nil)
    }

    @Test func exactlyTenPercentRemainingDoesNotCreateCandidate() {
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 90, resetsAt: now.addingTimeInterval(3600), kind: .fiveHour)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(from: snapshot, now: now) == nil)
    }

    @Test func moreThanTenPercentRemainingDoesNotCreateCandidate() {
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 89.99, resetsAt: now.addingTimeInterval(3600), kind: .fiveHour)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(from: snapshot, now: now) == nil)
    }

    @Test func pastResetTimeDoesNotCreateCandidate() {
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: now.addingTimeInterval(-1), kind: .fiveHour)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(from: snapshot, now: now) == nil)
    }

    @Test func existingIdentifierSuppressesDuplicateCandidate() {
        let resetsAt = now.addingTimeInterval(3600)
        let existing = FiveHourResetAlertCandidate.identifier(tool: .claudeCode, resetsAt: resetsAt)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: resetsAt, kind: .fiveHour)]
        )

        #expect(FiveHourResetAlertPlanner.candidate(
            from: snapshot,
            now: now,
            existingIdentifiers: [existing]
        ) == nil)
    }

    @Test func changedResetTimeCreatesNewCandidate() {
        let oldReset = now.addingTimeInterval(3600)
        let newReset = now.addingTimeInterval(7200)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [QuotaWindow(usedPercent: 100, resetsAt: newReset, kind: .fiveHour)]
        )

        let candidate = FiveHourResetAlertPlanner.candidate(
            from: snapshot,
            now: now,
            existingIdentifiers: [FiveHourResetAlertCandidate.identifier(tool: .claudeCode, resetsAt: oldReset)]
        )

        #expect(candidate?.resetsAt == newReset)
    }

    @Test func reconciliationCancelsObsoleteAlertsAndSchedulesOnlyMissingOnes() throws {
        let oldReset = now.addingTimeInterval(3600)
        let newReset = now.addingTimeInterval(7200)
        let candidate = try #require(FiveHourResetAlertPlanner.candidate(
            from: snapshot(
                confidence: .fresh,
                windows: [QuotaWindow(usedPercent: 95, resetsAt: newReset, kind: .fiveHour)]
            ),
            now: now
        ))
        let oldIdentifier = FiveHourResetAlertCandidate.identifier(
            tool: .claudeCode,
            resetsAt: oldReset
        )

        let replacement = FiveHourResetAlertReconciler.plan(
            candidates: [candidate],
            pendingIdentifiers: [oldIdentifier]
        )
        #expect(replacement.identifiersToCancel == [oldIdentifier])
        #expect(replacement.candidatesToSchedule == [candidate])

        let settled = FiveHourResetAlertReconciler.plan(
            candidates: [candidate],
            pendingIdentifiers: [candidate.identifier]
        )
        #expect(settled.identifiersToCancel.isEmpty)
        #expect(settled.candidatesToSchedule.isEmpty)

        let recovered = FiveHourResetAlertReconciler.plan(
            candidates: [],
            pendingIdentifiers: [candidate.identifier]
        )
        #expect(recovered.identifiersToCancel == [candidate.identifier])
    }

    @Test func antigravityLowFiveHourWithRemainingWeeklyCreatesScopedCandidate() {
        let resetsAt = now.addingTimeInterval(3600)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [
                QuotaWindow(
                    usedPercent: 95,
                    resetsAt: resetsAt,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "Five Hour Limit Remaining")
                ),
                QuotaWindow(
                    usedPercent: 33,
                    resetsAt: now.addingTimeInterval(86_400),
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-weekly", group: "Gemini Models", label: "Weekly Limit Remaining")
                )
            ],
            tool: .antigravity
        )

        let results = FiveHourResetAlertPlanner.candidates(from: snapshot, now: now)
        #expect(results.count == 1)
        #expect(results[0].tool == .antigravity)
        #expect(results[0].bucketID == "gemini-5h")
        #expect(results[0].groupName == "Gemini")
        #expect(results[0].resetsAt == resetsAt)
        #expect(results[0].identifier == FiveHourResetAlertCandidate.identifier(
            tool: .antigravity,
            bucketID: "gemini-5h",
            resetsAt: resetsAt
        ))
    }

    @Test func antigravityMultipleGroupsEmitDistinctCandidates() {
        let resetsAt = now.addingTimeInterval(3600)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [
                QuotaWindow(
                    usedPercent: 96,
                    resetsAt: resetsAt,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "5-hour")
                ),
                QuotaWindow(
                    usedPercent: 98,
                    resetsAt: resetsAt,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "3p-5h", group: "Claude and GPT models", label: "5-hour")
                )
            ],
            tool: .antigravity
        )

        let results = FiveHourResetAlertPlanner.candidates(from: snapshot, now: now)
        #expect(results.count == 2)
        #expect(Set(results.map(\.identifier)).count == 2)
        #expect(results.map(\.groupName) == ["Gemini", "Claude/GPT"])
    }

    @Test func antigravityWeeklyExhaustedLaterSuppressesFiveHourAlert() {
        let fiveHourReset = now.addingTimeInterval(3600)
        let weeklyReset = now.addingTimeInterval(86_400)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [
                QuotaWindow(
                    usedPercent: 100,
                    resetsAt: fiveHourReset,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "5-hour")
                ),
                QuotaWindow(
                    usedPercent: 100,
                    resetsAt: weeklyReset,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-weekly", group: "Gemini Models", label: "Weekly")
                )
            ],
            tool: .antigravity
        )

        #expect(FiveHourResetAlertPlanner.candidates(from: snapshot, now: now).isEmpty)
    }

    @Test func antigravityWeeklyExhaustedResettingEarlierAllowsFiveHourAlert() {
        let fiveHourReset = now.addingTimeInterval(7200)
        let weeklyReset = now.addingTimeInterval(3600)
        let snapshot = snapshot(
            confidence: .fresh,
            windows: [
                QuotaWindow(
                    usedPercent: 100,
                    resetsAt: fiveHourReset,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "5-hour")
                ),
                QuotaWindow(
                    usedPercent: 100,
                    resetsAt: weeklyReset,
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-weekly", group: "Gemini Models", label: "Weekly")
                )
            ],
            tool: .antigravity
        )

        let results = FiveHourResetAlertPlanner.candidates(from: snapshot, now: now)
        #expect(results.count == 1)
        #expect(results[0].bucketID == "gemini-5h")
    }

    @Test func antigravityStaleOrUnknownSnapshotEmitsNoCandidates() {
        let resetsAt = now.addingTimeInterval(3600)
        for confidence in [DataConfidence.stale, .unknown] {
            let snapshot = snapshot(
                confidence: confidence,
                windows: [
                    QuotaWindow(
                        usedPercent: 100,
                        resetsAt: resetsAt,
                        kind: .antigravityBucket,
                        antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "5-hour")
                    )
                ],
                tool: .antigravity
            )
            #expect(FiveHourResetAlertPlanner.candidates(from: snapshot, now: now).isEmpty)
        }
    }

    private func snapshot(
        confidence: DataConfidence,
        windows: [QuotaWindow],
        tool: ToolKind = .claudeCode
    ) -> QuotaSnapshot {
        QuotaSnapshot(
            tool: tool,
            plan: nil,
            windows: windows,
            confidence: confidence,
            source: "test",
            updatedAt: now.addingTimeInterval(-60)
        )
    }
}
