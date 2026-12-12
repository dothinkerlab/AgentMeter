import CloudKit
import Foundation
import Testing
@testable import AgentMeterCore

struct GeminiCLIAdapterTests {
    private func fixture(_ name: String) throws -> Data {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
        )
        return try Data(contentsOf: url)
    }

    private func makeTempHome() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GeminiCLIAdapterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent(".gemini", isDirectory: true),
            withIntermediateDirectories: true
        )
        return dir
    }

    // MARK: - Local Credential Resolution

    #if os(macOS)
    @Test func resolvesOAuthCredentialsWithMillisecondAndSecondExpiries() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let credsURL = home.appendingPathComponent(".gemini/oauth_creds.json")
        try Data(#"""
        {
          "access_token": "ya29.valid-ms",
          "refresh_token": "1//should-be-ignored",
          "id_token": "jwt-should-be-ignored",
          "expiry_date": 1750003600000
        }
        """#.utf8).write(to: credsURL)

        let resolvedMs = try GeminiCLIAdapter().resolveCredentials(home: home, now: now)
        #expect(resolvedMs.accessToken == "ya29.valid-ms")
        #expect(resolvedMs.expiresAt == Date(timeIntervalSince1970: 1_750_003_600))

        try Data(#"""
        {
          "access_token": "ya29.valid-s",
          "expiry_date": 1750001800
        }
        """#.utf8).write(to: credsURL)
        let resolvedS = try GeminiCLIAdapter().resolveCredentials(home: home, now: now)
        #expect(resolvedS.accessToken == "ya29.valid-s")
        #expect(resolvedS.expiresAt == Date(timeIntervalSince1970: 1_750_001_800))

        try Data(#"{"access_token": "ya29.no-expiry"}"#.utf8).write(to: credsURL)
        let resolvedNoExpiry = try GeminiCLIAdapter().resolveCredentials(home: home, now: now)
        #expect(resolvedNoExpiry.accessToken == "ya29.no-expiry")
        #expect(resolvedNoExpiry.expiresAt == nil)
    }

    @Test func rejectsMissingExpiredMalformedAndUnsupportedAuthTypes() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let adapter = GeminiCLIAdapter()

        #expect(throws: GeminiCLIAdapter.FetchError.notFound) {
            try adapter.resolveCredentials(home: home, now: now)
        }

        let credsURL = home.appendingPathComponent(".gemini/oauth_creds.json")
        try Data(#"{"access_token": "ya29.expired", "expiry_date": 1750000000000}"#.utf8)
            .write(to: credsURL)
        #expect(throws: GeminiCLIAdapter.FetchError.tokenExpired) {
            try adapter.resolveCredentials(home: home, now: now)
        }
        #expect(GeminiCLIAdapter.staleReason(for: GeminiCLIAdapter.FetchError.tokenExpired) == .authExpired)

        try Data("{not-json".utf8).write(to: credsURL)
        #expect(throws: GeminiCLIAdapter.FetchError.credentialReadFailed) {
            try adapter.resolveCredentials(home: home, now: now)
        }

        try Data(#"{"access_token": "   "}"#.utf8).write(to: credsURL)
        #expect(throws: GeminiCLIAdapter.FetchError.credentialReadFailed) {
            try adapter.resolveCredentials(home: home, now: now)
        }

        try Data(#"{"access_token": "ya29.valid", "expiry_date": 1750003600000}"#.utf8)
            .write(to: credsURL)
        let settingsURL = home.appendingPathComponent(".gemini/settings.json")

        try Data(#"{"security":{"auth":{"selectedType":"gemini-api-key"}}}"#.utf8)
            .write(to: settingsURL)
        #expect(throws: GeminiCLIAdapter.FetchError.unsupportedAuthType("gemini-api-key")) {
            try adapter.resolveCredentials(home: home, now: now)
        }

        try Data(#"{"selectedAuthType":"vertex-ai"}"#.utf8).write(to: settingsURL)
        #expect(throws: GeminiCLIAdapter.FetchError.unsupportedAuthType("vertex-ai")) {
            try adapter.resolveCredentials(home: home, now: now)
        }

        try Data(#"{"security":{"auth":{"selectedType":"oauth-personal"}}}"#.utf8)
            .write(to: settingsURL)
        let allowed = try adapter.resolveCredentials(home: home, now: now)
        #expect(allowed.accessToken == "ya29.valid")
    }
    #endif

    // MARK: - LoadCodeAssist & Quota Parsing

    @Test func parsesLoadCodeAssistVariantsAndTierMapping() throws {
        let adapter = GeminiCLIAdapter()
        let sample = try adapter.parseLoadCodeAssist(data: fixture("gemini_cli_load_code_assist_sample"))
        #expect(sample.projectID == "gen-lang-client-0123456789")
        #expect(sample.plan == "AI Pro")

        let objectProject = adapter.parseLoadCodeAssist(data: Data(#"""
        {
          "cloudaicompanionProject": { "id": "proj-obj-1" },
          "currentTier": { "id": "standard-tier", "name": "Ignored" }
        }
        """#.utf8))
        #expect(objectProject.projectID == "proj-obj-1")
        #expect(objectProject.plan == "Standard")

        let freeTier = adapter.parseLoadCodeAssist(data: Data(#"""
        { "currentTier": { "id": "free-tier" } }
        """#.utf8))
        #expect(freeTier.projectID == nil)
        #expect(freeTier.plan == "Free")

        let ultraTier = adapter.parseLoadCodeAssist(data: Data(#"""
        { "currentTier": { "id": "g1-ultra-tier" } }
        """#.utf8))
        #expect(ultraTier.plan == "AI Ultra")

        let customTier = adapter.parseLoadCodeAssist(data: Data(#"""
        { "currentTier": { "id": "custom-partner-tier", "name": "Partner Plan" } }
        """#.utf8))
        #expect(customTier.plan == "Partner Plan")
    }

    @Test func parsesFixtureWithVertexDedupTightestBucketSortingAndBoundaries() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let snapshot = try GeminiCLIAdapter().parseQuotaResponse(
            data: fixture("gemini_cli_quota_sample"),
            plan: "AI Pro",
            now: now
        )

        #expect(snapshot.tool == .gemini)
        #expect(snapshot.plan == "AI Pro")
        #expect(snapshot.confidence == .fresh)
        #expect(snapshot.collectedBy == .mac)
        #expect(snapshot.source == GeminiCLIAdapter.source)
        #expect(snapshot.updatedAt == now)

        #expect(snapshot.windows.map { $0.modelBucket?.label } == [
            "Gemini 3 Pro",
            "Gemini 2.5 Pro",
            "Gemini 2.5 Flash",
            "Gemini 2.5 Flash Lite",
        ])

        #expect(snapshot.windows[0].usedPercent == 100)
        #expect(snapshot.windows[0].remainingPercent == 0)
        #expect(snapshot.windows[0].resetsAt != nil)

        #expect(abs(snapshot.windows[1].usedPercent - 37.5) < 0.001)
        #expect(abs(snapshot.windows[1].remainingPercent - 62.5) < 0.001)
        #expect(snapshot.windows[1].modelBucket?.id == "gemini-2.5-pro")

        #expect(snapshot.windows[2].usedPercent == 0)
        #expect(snapshot.windows[2].remainingPercent == 100)
        #expect(snapshot.windows[2].resetsAt == nil)

        #expect(abs(snapshot.windows[3].usedPercent - 8) < 0.001)
        #expect(snapshot.windows[3].resetsAt != nil)
    }

    @Test func keepsVertexOnlyBucketsAndStripsSuffixForLabelAndTieBreaksResetTime() throws {
        let data = Data(#"""
        {
          "buckets": [
            { "modelId": "gemini-2.5-pro_vertex", "remainingFraction": 0.5, "resetTime": "2026-12-02T04:00:00Z" },
            { "modelId": "gemini-2.5-pro_vertex", "remainingFraction": 0.5, "resetTime": "2026-12-02T02:00:00.250Z" }
          ]
        }
        """#.utf8)
        let snapshot = try GeminiCLIAdapter().parseQuotaResponse(data: data)
        #expect(snapshot.windows.count == 1)
        #expect(snapshot.windows[0].modelBucket?.label == "Gemini 2.5 Pro")
        #expect(snapshot.windows[0].usedPercent == 50)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expected = try #require(iso.date(from: "2026-12-02T02:00:00.250Z"))
        #expect(snapshot.windows[0].resetsAt == expected)
    }

    @Test func rejectsEmptyOrInvalidBuckets() {
        #expect(throws: GeminiCLIAdapter.FetchError.decode) {
            try GeminiCLIAdapter().parseQuotaResponse(data: Data(#"{"buckets":[]}"#.utf8))
        }
        #expect(throws: GeminiCLIAdapter.FetchError.decode) {
            try GeminiCLIAdapter().parseQuotaResponse(
                data: Data(#"{"buckets":[{"modelId":"","remainingFraction":1.5}]}"#.utf8)
            )
        }
        #expect(throws: GeminiCLIAdapter.FetchError.decode) {
            try GeminiCLIAdapter().parseQuotaResponse(data: Data("{broken".utf8))
        }
    }

    // MARK: - Network Fetch & Coordinator Integration

    @Test func fetchSendsExpectedRequestsAndFallsBackToEmptyProject() async throws {
        let suite = "GeminiFetch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let coordinator = SubscriptionRequestCoordinator(defaults: defaults, now: { now })
        let recorder = MockRequestRecorder()
        let loadData = try fixture("gemini_cli_load_code_assist_sample")
        let quotaData = try fixture("gemini_cli_quota_sample")

        let snapshot = try await GeminiCLIAdapter().fetch(
            credentials: .init(accessToken: "ya29.test-token", expiresAt: now.addingTimeInterval(600)),
            coordinator: coordinator,
            send: { request in
                await recorder.record(request)
                if request.url == GeminiCLIAdapter.loadCodeAssistURL {
                    return (loadData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (quotaData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            now: now
        )

        #expect(snapshot.plan == "AI Pro")
        #expect(snapshot.windows.count == 4)
        let requests = await recorder.snapshot()
        #expect(requests.count == 2)
        #expect(requests[0].url == GeminiCLIAdapter.loadCodeAssistURL)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer ya29.test-token")
        #expect(requests[1].url == GeminiCLIAdapter.retrieveUserQuotaURL)
        let body = try #require(requests[1].httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(body.contains("gen-lang-client-0123456789"))

        // Without projectID in loadCodeAssist response, retrieveUserQuota receives `{}`
        let fallbackRecorder = MockRequestRecorder()
        let fallbackSnapshot = try await GeminiCLIAdapter().fetch(
            credentials: .init(accessToken: "ya29.no-proj"),
            coordinator: coordinator,
            send: { request in
                await fallbackRecorder.record(request)
                if request.url == GeminiCLIAdapter.loadCodeAssistURL {
                    return (Data(#"{"currentTier":{"id":"free-tier"}}"#.utf8),
                            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
                return (quotaData, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            now: now
        )
        #expect(fallbackSnapshot.plan == "Free")
        let fallbackRequests = await fallbackRecorder.snapshot()
        #expect(fallbackRequests[1].httpBody == Data("{}".utf8))
    }

    @Test func fetchMapsUnauthorizedRateLimitAndRedirects() async throws {
        let suite = "GeminiErrors.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let coordinator = SubscriptionRequestCoordinator(defaults: defaults, now: { now })
        let adapter = GeminiCLIAdapter()

        await #expect(throws: GeminiCLIAdapter.FetchError.unauthorized) {
            try await adapter.fetch(
                credentials: .init(accessToken: "ya29.401"),
                coordinator: coordinator,
                send: { req in
                    (Data(), HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                },
                now: now
            )
        }

        await #expect(throws: GeminiCLIAdapter.FetchError.transport) {
            try await adapter.fetch(
                credentials: .init(accessToken: "ya29.302"),
                coordinator: coordinator,
                send: { req in
                    (Data(), HTTPURLResponse(url: req.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!)
                },
                now: now
            )
        }

        let rateCalls = CallCounter()
        do {
            _ = try await adapter.fetch(
                credentials: .init(accessToken: "ya29.429"),
                coordinator: coordinator,
                send: { req in
                    await rateCalls.increment()
                    return (Data("{}".utf8), HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!)
                },
                now: now
            )
            Issue.record("expected rate limit")
        } catch let failure as ProviderRequestFailure {
            #expect(failure.isRateLimited)
            #expect(failure.retryAt == now.addingTimeInterval(60))
        }

        // Second call during cooldown skips network send
        await #expect(throws: ProviderRequestFailure.self) {
            try await adapter.fetch(
                credentials: .init(accessToken: "ya29.429"),
                coordinator: coordinator,
                send: { req in
                    await rateCalls.increment()
                    return (Data("{}".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                },
                now: now.addingTimeInterval(10)
            )
        }
        #expect(await rateCalls.count == 1)
    }

    // MARK: - CloudKit RecordMapping & Backward Compatibility

    @Test func recordMappingRoundTripsGeminiSnapshotAndLegacyQuotaWindow() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let original = try GeminiCLIAdapter().parseQuotaResponse(
            data: fixture("gemini_cli_quota_sample"),
            plan: "AI Pro",
            now: now
        )
        let record = try RecordMapping.makeRecord(from: original)
        #expect(record.recordType == "QuotaSnapshot")
        #expect(record.recordID.recordName == "snapshot-gemini")

        let restored = try RecordMapping.snapshot(from: record)
        #expect(restored == original)
        #expect(QuotaWindowLabel.string(for: restored.windows[0], style: .short) == "Gemini 3 Pro")

        let legacyJSON = Data(#"{"usedPercent":45,"kind":"fiveHour"}"#.utf8)
        let legacyDecoded = try JSONDecoder().decode(QuotaWindow.self, from: legacyJSON)
        #expect(legacyDecoded.modelBucket == nil)
        #expect(legacyDecoded.displayIdentifier == "fiveHour")
    }
}

private actor MockRequestRecorder {
    private var items: [URLRequest] = []
    func record(_ request: URLRequest) { items.append(request) }
    func snapshot() -> [URLRequest] { items }
}

private actor CallCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
