import Foundation
import Testing
@testable import AgentMeterCore

struct AntigravityResumePolicyTests {
    private let base = Date(timeIntervalSince1970: 2_000_000_000)

    private let geminiDescription = "Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)"
    private let thirdPartyDescription = "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5"

    @Test func resolvesModelGroupUsingDescriptionAndStripsEffortSuffix() {
        let groups = makeGroups(gemini5h: 0.9, geminiWeekly: 0.67, thirdParty5h: 1.0, thirdPartyWeekly: 1.0)
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "gemini-4-neon-high", in: groups)?.name == "Gemini Models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "gemini-4-carbon-xhigh", in: groups)?.name == "Gemini Models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "claude-opus-5.5", in: groups)?.name == "Claude and GPT models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "claude-sonnet-5.5-medium", in: groups)?.name == "Claude and GPT models")
    }

    @Test func resolvesModelGroupViaFamilyFallbackAndFailsClosedWhenAmbiguousOrMissing() {
        let groupsWithoutDescriptions = [
            AntigravityResumeQuota.Group(
                name: "Gemini Models",
                description: nil,
                buckets: [.init(id: "gemini-5h", name: "5-hour", remainingFraction: 1)]
            ),
            AntigravityResumeQuota.Group(
                name: "Claude and GPT models",
                description: nil,
                buckets: [.init(id: "3p-5h", name: "5-hour", remainingFraction: 1)]
            )
        ]

        #expect(AntigravityResumePolicy.resolveGroup(modelName: "gemini-4-future-low", in: groupsWithoutDescriptions)?.name == "Gemini Models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "orchestrator-neon", in: groupsWithoutDescriptions)?.name == "Gemini Models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "claude-opus-9", in: groupsWithoutDescriptions)?.name == "Claude and GPT models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "gpt-6", in: groupsWithoutDescriptions)?.name == "Claude and GPT models")
        #expect(AntigravityResumePolicy.resolveGroup(modelName: nil, in: groupsWithoutDescriptions) == nil)
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "unknown-model", in: groupsWithoutDescriptions) == nil)
        #expect(AntigravityResumePolicy.resolveGroup(modelName: "gemini-claude-hybrid", in: groupsWithoutDescriptions) == nil)
    }

    @Test func dualBucketGuardWaitsOnWeeklyOrFiveHourAndReadiesWhenBothPositive() {
        let fiveHourReset = base.addingTimeInterval(3600)
        let weeklyReset = base.addingTimeInterval(86_400)
        let candidate = makeCandidate(model: "gemini-4-neon-high")
        let session = makeSession(now: base.addingTimeInterval(10))

        let weeklyBlocked = AntigravityResumeQuota(
            observedAt: base.addingTimeInterval(10),
            groups: makeGroups(
                gemini5h: 1.0,
                gemini5hReset: fiveHourReset,
                geminiWeekly: 0.0,
                geminiWeeklyReset: weeklyReset,
                thirdParty5h: 1.0,
                thirdPartyWeekly: 1.0
            )
        )
        #expect(
            AntigravityResumePolicy.evaluate(candidate, quota: weeklyBlocked, session: session, now: base.addingTimeInterval(15))
                == .waiting(until: weeklyReset.addingTimeInterval(20))
        )

        let fiveHourBlocked = AntigravityResumeQuota(
            observedAt: base.addingTimeInterval(10),
            groups: makeGroups(
                gemini5h: 0.0,
                gemini5hReset: fiveHourReset,
                geminiWeekly: 0.67,
                geminiWeeklyReset: weeklyReset,
                thirdParty5h: 1.0,
                thirdPartyWeekly: 1.0
            )
        )
        #expect(
            AntigravityResumePolicy.evaluate(candidate, quota: fiveHourBlocked, session: session, now: base.addingTimeInterval(15))
                == .waiting(until: fiveHourReset.addingTimeInterval(20))
        )

        let readyQuota = AntigravityResumeQuota(
            observedAt: base.addingTimeInterval(10),
            groups: makeGroups(
                gemini5h: 0.95,
                gemini5hReset: fiveHourReset,
                geminiWeekly: 0.67,
                geminiWeeklyReset: weeklyReset,
                thirdParty5h: 0.0,
                thirdPartyWeekly: 0.0
            )
        )
        #expect(
            AntigravityResumePolicy.evaluate(candidate, quota: readyQuota, session: session, now: base.addingTimeInterval(15))
                == .ready(groupName: "Gemini Models")
        )
    }

    @Test func enforcesSessionAndFreshnessGates() {
        let now = base.addingTimeInterval(120)
        let candidate = makeCandidate(model: "gemini-4-neon-high")
        let freshQuota = AntigravityResumeQuota(
            observedAt: now.addingTimeInterval(-10),
            groups: makeGroups(gemini5h: 0.9, geminiWeekly: 0.8, thirdParty5h: 1.0, thirdPartyWeekly: 1.0)
        )

        #expect(AntigravityResumePolicy.evaluate(candidate, quota: freshQuota, session: makeSession(isUnlocked: false, now: now), now: now) == .blocked(.sessionLocked))
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: freshQuota, session: makeSession(isIdle: false, now: now), now: now) == .blocked(.sessionActive))
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: freshQuota, session: makeSession(isArchived: true, now: now), now: now) == .blocked(.sessionArchived))
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: freshQuota, session: makeSession(isTopLevel: false, now: now), now: now) == .blocked(.sessionSubagent))
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: freshQuota, session: makeSession(stepIndex: 99, now: now), now: now) == .blocked(.sessionChanged))
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: freshQuota, session: makeSession(now: now.addingTimeInterval(-20)), now: now) == .blocked(.sessionIndexUnavailable))

        let staleQuota = AntigravityResumeQuota(
            observedAt: now.addingTimeInterval(-61),
            groups: makeGroups(gemini5h: 0.9, geminiWeekly: 0.8, thirdParty5h: 1.0, thirdPartyWeekly: 1.0)
        )
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: staleQuota, session: makeSession(now: now), now: now) == .blocked(.quotaUnknown))

        let unknownModel = makeCandidate(model: nil)
        #expect(AntigravityResumePolicy.evaluate(unknownModel, quota: freshQuota, session: makeSession(now: now), now: now) == .blocked(.modelGroupUnknown))
    }

    @Test func expiredLowBucketIsBlockedAsQuotaUnknown() {
        let now = base.addingTimeInterval(30)
        let candidate = makeCandidate(model: "gemini-4-neon-high")
        let session = makeSession(now: now)
        let quota = AntigravityResumeQuota(
            observedAt: now.addingTimeInterval(-5),
            groups: makeGroups(
                gemini5h: 0.02,
                gemini5hReset: now.addingTimeInterval(-10),
                geminiWeekly: 0.8,
                geminiWeeklyReset: now.addingTimeInterval(3600),
                thirdParty5h: 1.0,
                thirdPartyWeekly: 1.0
            )
        )
        #expect(AntigravityResumePolicy.evaluate(candidate, quota: quota, session: session, now: now) == .blocked(.quotaUnknown))
    }

    private func makeCandidate(model: String?) -> AntigravityResumeCandidate {
        AntigravityResumeCandidate(
            conversationID: "11111111-1111-1111-1111-111111111111",
            failedStepIndex: 7,
            detectedAt: base,
            projectName: "demo",
            workspacePath: "/tmp/demo",
            modelName: model
        )
    }

    private func makeSession(
        stepIndex: Int = 7,
        isIdle: Bool = true,
        isArchived: Bool = false,
        isTopLevel: Bool = true,
        isUnlocked: Bool = true,
        now: Date
    ) -> AntigravityResumeSessionEvidence {
        AntigravityResumeSessionEvidence(
            conversationID: "11111111-1111-1111-1111-111111111111",
            latestStepIndex: stepIndex,
            isIdle: isIdle,
            isArchived: isArchived,
            isTopLevel: isTopLevel,
            isUnlocked: isUnlocked,
            observedAt: now
        )
    }

    private func makeGroups(
        gemini5h: Double,
        gemini5hReset: Date? = nil,
        geminiWeekly: Double,
        geminiWeeklyReset: Date? = nil,
        thirdParty5h: Double,
        thirdPartyWeekly: Double
    ) -> [AntigravityResumeQuota.Group] {
        [
            .init(
                name: "Gemini Models",
                description: geminiDescription,
                buckets: [
                    .init(id: "gemini-weekly", name: "Weekly Limit Remaining", window: "weekly", remainingFraction: geminiWeekly, resetsAt: geminiWeeklyReset),
                    .init(id: "gemini-5h", name: "Five Hour Limit Remaining", window: "5h", remainingFraction: gemini5h, resetsAt: gemini5hReset)
                ]
            ),
            .init(
                name: "Claude and GPT models",
                description: thirdPartyDescription,
                buckets: [
                    .init(id: "3p-weekly", name: "Weekly Limit Remaining", window: "weekly", remainingFraction: thirdPartyWeekly),
                    .init(id: "3p-5h", name: "Five Hour Limit Remaining", window: "5h", remainingFraction: thirdParty5h)
                ]
            )
        ]
    }
}
