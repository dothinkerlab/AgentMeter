import CloudKit
import Foundation
import Testing
@testable import AgentMeterCore

struct PlanProviderTests {
    @Test func catalogOrderAndMappingsAreStable() {
        #expect(PlanProviderKind.allCases == [
            .chatGPT, .claude, .cursor, .kimiCode, .glmCoding, .miniMax, .arkCoding, .arkAgent,
            .copilot, .windsurf, .jetBrainsAI, .zed, .antigravity, .gemini,
        ])
        #expect(PlanProviderKind.chatGPT.toolKind == .codex)
        #expect(PlanProviderKind.claude.toolKind == .claudeCode)
        #expect(PlanProviderKind.cursor.toolKind == .cursor)
        #expect(PlanProviderKind.cursor.collectionMode == .macAutomatic)
        #expect(PlanProviderKind.chatGPT.collectionMode == .macAutomatic)
        #expect(PlanProviderKind.claude.manualProvider == nil)
        #expect(PlanProviderKind.kimiCode.manualProvider == .kimiCode)
        #expect(PlanProviderKind.glmCoding.collectionMode == .deviceConfigured)
        #expect(PlanProviderKind.copilot.manualProvider == .copilot)
        #expect(PlanProviderKind.windsurf.collectionMode == .macAutomatic)
        #expect(PlanProviderKind.antigravity.toolKind == .antigravity)
        #expect(PlanProviderKind.antigravity.collectionMode == .macAutomatic)
        #expect(PlanProviderKind.antigravity.manualProvider == nil)
        #expect(PlanProviderKind.gemini.toolKind == .gemini)
        #expect(PlanProviderKind.gemini.collectionMode == .macAutomatic)
        #expect(PlanProviderKind.gemini.manualProvider == nil)
    }

    @Test func mainVisibilityDefaultsOnAndPersistsIndependently() throws {
        let suite = "PlanProviderTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(MainToolVisibilityPreferences.key(for: .codex) ==
                "mainToolVisibility.codex.enabled")
        #expect(MainToolVisibilityPreferences.key(for: .claudeCode) ==
                "mainToolVisibility.claudeCode.enabled")
        #expect(MainToolVisibilityPreferences.isVisible(.codex, defaults: defaults))
        #expect(MainToolVisibilityPreferences.isVisible(.claudeCode, defaults: defaults))

        MainToolVisibilityPreferences.setVisible(false, for: .codex, defaults: defaults)
        #expect(!MainToolVisibilityPreferences.isVisible(.codex, defaults: defaults))
        #expect(MainToolVisibilityPreferences.isVisible(.claudeCode, defaults: defaults))
        #expect(MainToolVisibilityPreferences.visibleTools(
            in: [.codex, .claudeCode, .kimiCode], defaults: defaults
        ) == [.claudeCode, .kimiCode])

        MainToolVisibilityPreferences.setVisible(false, for: .kimiCode, defaults: defaults)
        #expect(MainToolVisibilityPreferences.isVisible(.kimiCode, defaults: defaults))
    }

    @Test func serviceAccountCatalogAcceptsMacAntigravityBuckets() throws {
        var display = ServiceAccountDisplay(name: "Work", provider: "antigravity", device: .mac)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        display.apply(QuotaSnapshot(
            tool: .antigravity,
            plan: nil,
            windows: [
                .init(
                    usedPercent: 12,
                    resetsAt: now.addingTimeInterval(3600),
                    kind: .antigravityBucket,
                    antigravityBucket: .init(
                        id: "gemini-5h",
                        group: "Gemini Models",
                        label: "Five Hour Limit Remaining"
                    )
                )
            ],
            confidence: .fresh,
            collectedBy: .mac,
            source: "antigravity_cli_usage",
            updatedAt: now
        ))
        let catalog = try ServiceAccountCloud.Catalog(revision: now, accounts: [display])
        let data = try JSONEncoder().encode(catalog)
        let decoded = try JSONDecoder().decode(ServiceAccountCloud.Catalog.self, from: data)
        try decoded.validate()
        #expect(decoded == catalog)
        #expect(decoded.accounts.first?.providerName == "Google Antigravity")
    }

    @Test func antigravityBucketDisplayNormalizesOrderingAndLabels() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let windows = [
            QuotaWindow(
                usedPercent: 15,
                resetsAt: now.addingTimeInterval(7200),
                kind: .antigravityBucket,
                antigravityBucket: .init(id: "gemini-week", group: "Gemini Models", label: "Weekly Limit Remaining")
            ),
            QuotaWindow(
                usedPercent: 30,
                resetsAt: now.addingTimeInterval(3600),
                kind: .antigravityBucket,
                antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "Five Hour Limit Remaining")
            ),
            QuotaWindow(
                usedPercent: 75,
                resetsAt: nil,
                kind: .antigravityBucket,
                antigravityBucket: .init(id: "3p-week", group: "Claude and GPT models", label: "Weekly")
            ),
            QuotaWindow(
                usedPercent: 10,
                resetsAt: nil,
                kind: .antigravityBucket,
                antigravityBucket: .init(id: "3p-5h", group: "Claude and GPT models", label: "5-hour")
            ),
        ]

        let ordered = AntigravityBucketDisplay.ordered(windows)
        #expect(ordered.map { $0.antigravityBucket?.id } == ["gemini-5h", "gemini-week", "3p-5h", "3p-week"])
        #expect(AntigravityBucketDisplay.displayLabel(for: "Five Hour Limit Remaining") == "5H")
        #expect(AntigravityBucketDisplay.displayLabel(for: "Weekly Limit Remaining") == "Weekly")
        #expect(QuotaWindowLabel.string(for: ordered[0], style: .full) == "5H")
        #expect(QuotaWindowLabel.string(for: ordered[1], style: .short) == "Weekly")
    }

    @Test func antigravityTokenBoundaryFallbackAndGroupFormatting() {
        for raw in ["five_hour", "gemini-5h", "Quota (5h)", "5hr", "5小时", "5 小时", "五小时"] {
            #expect(AntigravityBucketDisplay.isFiveHour(raw))
            #expect(AntigravityBucketDisplay.displayLabel(for: raw) == "5H")
        }
        for raw in ["50 credits", "5-day", "15h", "Monthly", "Weekly"] {
            #expect(!AntigravityBucketDisplay.isFiveHour(raw))
        }
        for raw in ["7d", "7-day", "1w", "Weekly", "每周"] {
            #expect(AntigravityBucketDisplay.isWeekly(raw))
            #expect(AntigravityBucketDisplay.displayLabel(for: raw) == "Weekly")
        }
        for raw in ["5h", "17d", "Monthly", "5-hour"] {
            #expect(!AntigravityBucketDisplay.isWeekly(raw))
        }

        #expect(AntigravityBucketDisplay.bucketRank(label: "Session", id: "gemini-5h") == 0)
        #expect(AntigravityBucketDisplay.bucketRank(label: "Rolling", id: "bucket-a", window: "7d") == 1)
        #expect(AntigravityBucketDisplay.displayLabel(for: "Session", id: "gemini-5h") == "5H")
        #expect(AntigravityBucketDisplay.displayLabel(for: "Rolling", id: "bucket-a", window: "weekly") == "Weekly")
        #expect(AntigravityBucketDisplay.denseBucketSuffix(for: "Session", id: "gemini-5h") == "5H")
        #expect(AntigravityBucketDisplay.denseBucketSuffix(for: "Rolling", id: "bucket-a", window: "weekly") == "W")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let opaqueOrdered = AntigravityBucketDisplay.ordered([
            QuotaWindow(
                usedPercent: 10,
                resetsAt: now.addingTimeInterval(7200),
                kind: .antigravityBucket,
                antigravityBucket: .init(id: "gemini-7d", group: "Gemini Models", label: "Rolling")
            ),
            QuotaWindow(
                usedPercent: 25,
                resetsAt: now.addingTimeInterval(3600),
                kind: .antigravityBucket,
                antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "Session")
            ),
        ])
        #expect(opaqueOrdered.map { $0.antigravityBucket?.id } == ["gemini-5h", "gemini-7d"])
        #expect(QuotaWindowLabel.string(for: opaqueOrdered[0], style: .full) == "5H")

        #expect(AntigravityBucketDisplay.shortGroupName(for: "Gemini Models") == "Gemini")
        #expect(AntigravityBucketDisplay.shortGroupName(for: "Claude and GPT models") == "Claude/GPT")
        #expect(AntigravityBucketDisplay.shortGroupName(for: "Claude & GPT Models") == "Claude/GPT")
        #expect(AntigravityBucketDisplay.shortGroupName(for: "Models") == "Models")
        #expect(AntigravityBucketDisplay.shortGroupName(for: "Image Generation") == "Image Generation")
        #expect(AntigravityBucketDisplay.shortGroupName(for: "  ") == "")

        #expect(AntigravityBucketDisplay.compactResetText(for: now.addingTimeInterval(4 * 3600 + 12 * 60), now: now) == "4h12m")
        #expect(AntigravityBucketDisplay.compactResetText(for: now.addingTimeInterval(-5), now: now) == L10n.string("已重置"))
        #expect(AntigravityBucketDisplay.compactResetText(for: nil, now: now) == "—")
    }

    @Test func serviceAccountCloudValidatesSelfHealsAndSkipsUnknownNonBillingProviders() throws {
        let cloud = ServiceAccountCloud()
        let recordID = CKRecord.ID(recordName: "named-quotas-mac")
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        var antigravity = ServiceAccountDisplay(name: "Work", provider: "antigravity", device: .mac)
        antigravity.apply(QuotaSnapshot(
            tool: .antigravity,
            plan: nil,
            windows: [
                .init(
                    usedPercent: 20,
                    resetsAt: now.addingTimeInterval(3600),
                    kind: .antigravityBucket,
                    antigravityBucket: .init(id: "gemini-5h", group: "Gemini Models", label: "5H")
                )
            ],
            confidence: .fresh,
            collectedBy: .mac,
            source: "antigravity_cli_usage",
            updatedAt: now
        ))

        let older = try ServiceAccountCloud.Catalog(revision: Date(timeIntervalSince1970: 100), accounts: [antigravity])
        let newer = try ServiceAccountCloud.Catalog(revision: Date(timeIntervalSince1970: 200), accounts: [antigravity])

        let corrupt = CKRecord(recordType: ServiceAccountCloud.recordType, recordID: recordID)
        corrupt["payloadJSON"] = "{broken" as CKRecordValue
        #expect(cloud.shouldOverwrite(existing: corrupt, with: older))

        let newerRecord = CKRecord(recordType: ServiceAccountCloud.recordType, recordID: recordID)
        newerRecord["payloadJSON"] = String(decoding: try JSONEncoder().encode(newer), as: UTF8.self) as CKRecordValue
        #expect(!cloud.shouldOverwrite(existing: newerRecord, with: older))

        let revision = now.timeIntervalSinceReferenceDate
        let antigravityJSON = String(decoding: try JSONEncoder().encode(antigravity), as: UTF8.self)
        let futureProviderJSON = """
        {"id":"\(UUID().uuidString)","name":"Next","provider":"futurePlan","device":"mac","updatedAt":\(revision),"confidence":"fresh","windows":[{"usedPercent":50,"kind":"futureBucket"}],"amounts":[]}
        """
        let forwardRecord = CKRecord(recordType: ServiceAccountCloud.recordType, recordID: recordID)
        forwardRecord["payloadJSON"] = #"{"revision":\#(revision),"accounts":[\#(antigravityJSON),\#(futureProviderJSON)]}"# as CKRecordValue
        let decoded = try cloud.decode(forwardRecord)
        #expect(decoded.accounts == [antigravity])

        let disallowedRecord = CKRecord(recordType: ServiceAccountCloud.recordType, recordID: recordID)
        disallowedRecord["payloadJSON"] = """
        {"revision":\(revision),"accounts":[{"id":"\(UUID().uuidString)","name":"DS","provider":"deepSeek","device":"mac","updatedAt":\(revision),"confidence":"fresh","windows":[],"amounts":[]}]}
        """ as CKRecordValue
        #expect(throws: ServiceAccountCloud.Failure.self) { try cloud.decode(disallowedRecord) }
    }
}
