import CloudKit
import Foundation
import Testing
@testable import AgentMeterCore

struct GeminiWebAdapterTests {
    private func fixture(_ name: String) throws -> Data {
        let url = try #require(
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")
        )
        return try Data(contentsOf: url)
    }

    @Test func executeQueryURLPercentEncodesSignatureAndVariables() {
        let url = GeminiWebAdapter.executeQueryURL.absoluteString
        #expect(url.hasPrefix("https://gemini.google.com/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?"))
        #expect(url.contains("query_signature=2%2FdWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g%3D"))
        #expect(url.contains("variables=%7B%22g1Request%22"))
        #expect(url.contains("GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"))
    }

    @Test func cookieHeaderNormalizerValidatesAndPreservesMultipleGoogleCookies() throws {
        let normalized = try GeminiWebCookieHeader.normalize(
            "Cookie: __Secure-1PSID=abc=123; SID=xyz.987; __Secure-1PSID=def; "
        )
        #expect(normalized == "__Secure-1PSID=abc=123; SID=xyz.987; __Secure-1PSID=def")

        #expect(throws: GeminiWebAdapter.FetchError.missingCookie) {
            try GeminiWebCookieHeader.normalize("   ")
        }
        #expect(throws: GeminiWebAdapter.FetchError.missingCookie) {
            try GeminiWebCookieHeader.normalize("Cookie:   ")
        }
        #expect(throws: GeminiWebAdapter.FetchError.invalidCookie) {
            try GeminiWebCookieHeader.normalize("SID=abc\nNID=def")
        }
        #expect(throws: GeminiWebAdapter.FetchError.invalidCookie) {
            try GeminiWebCookieHeader.normalize("SID=abc;;NID=def")
        }
        #expect(throws: GeminiWebAdapter.FetchError.invalidCookie) {
            try GeminiWebCookieHeader.normalize("not-a-pair")
        }
        #expect(throws: GeminiWebAdapter.FetchError.invalidCookie) {
            try GeminiWebCookieHeader.normalize("SID=")
        }
    }

    @Test func parsesXSSIPrefixedFixtureWithBothWindowsAndTiers() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let snapshot = try GeminiWebAdapter().parse(
            data: fixture("gemini_web_usage_sample"),
            now: now
        )

        #expect(snapshot.tool == .gemini)
        #expect(snapshot.plan == "Pro")
        #expect(snapshot.confidence == .fresh)
        #expect(snapshot.collectedBy == .mac)
        #expect(snapshot.source == GeminiWebAdapter.source)
        #expect(snapshot.updatedAt == now)
        #expect(snapshot.windows.count == 2)

        let fiveHour = try #require(snapshot.window(.fiveHour))
        #expect(abs(fiveHour.usedPercent - 42.5) < 0.001)
        #expect(abs(fiveHour.remainingPercent - 57.5) < 0.001)
        #expect(fiveHour.resetsAt != nil)

        let weekly = try #require(snapshot.window(.sevenDay))
        #expect(weekly.usedPercent == 0)
        #expect(weekly.remainingPercent == 100)
        #expect(weekly.resetsAt != nil)
    }

    @Test func mapsTiersMissingResetsAndAuthOrSchemaFailures() throws {
        let adapter = GeminiWebAdapter()

        let ultraData = Data(#"""
        [
          {
            "data": {
              "viewer": {
                "rpcs": {
                  "getUsageInfo": {
                    "subscriptionTier": "TIER2",
                    "pools": [
                      { "poolType": "GXU_WEEKLY", "percentageUsed": 0.9 }
                    ]
                  }
                }
              }
            }
          }
        ]
        """#.utf8)
        let ultra = try adapter.parse(data: ultraData)
        #expect(ultra.plan == "Ultra")
        #expect(ultra.windows.count == 1)
        let weekly = try #require(ultra.window(.sevenDay))
        #expect(abs(weekly.usedPercent - 90) < 0.001)
        #expect(weekly.resetsAt == nil)

        #expect(throws: GeminiWebAdapter.FetchError.authExpired) {
            try adapter.parse(data: Data("<html><body>Sign in</body></html>".utf8))
        }
        #expect(throws: GeminiWebAdapter.FetchError.authExpired) {
            try adapter.parse(data: Data(#"[{"data":{"viewer":null}}]"#.utf8))
        }
        #expect(throws: GeminiWebAdapter.FetchError.noUsageWindows) {
            try adapter.parse(data: Data(#"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[]}}}}}]"#.utf8))
        }
        #expect(throws: GeminiWebAdapter.FetchError.noUsageWindows) {
            try adapter.parse(data: Data(#"[{"data":{"viewer":{"rpcs":{"getUsageInfo":{"pools":[{"poolType":"GXU_FIVE_HOURLY","percentageUsed":true}]}}}}}]"#.utf8))
        }
        #expect(throws: GeminiWebAdapter.FetchError.decode) {
            try adapter.parse(data: Data(#"{"data":{}}"#.utf8))
        }
        #expect(throws: GeminiWebAdapter.FetchError.decode) {
            try adapter.parse(data: Data("{broken".utf8))
        }
    }

    @Test func fetchSendsExpectedHeadersAndMapsErrors() async throws {
        let suite = "GeminiWebFetch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let coordinator = SubscriptionRequestCoordinator(defaults: defaults, now: { now })
        let adapter = GeminiWebAdapter()
        let recorder = WebRequestRecorder()
        let fixtureData = try fixture("gemini_web_usage_sample")

        let snapshot = try await adapter.fetch(
            cookie: "Cookie: SID=test-sid; __Secure-1PSID=test-psid",
            coordinator: coordinator,
            send: { request in
                await recorder.record(request)
                return (
                    fixtureData,
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            },
            now: now
        )
        #expect(snapshot.windows.count == 2)
        let recorded = try #require(await recorder.first())
        #expect(recorded.httpMethod == "GET")
        #expect(recorded.url == GeminiWebAdapter.executeQueryURL)
        #expect(recorded.value(forHTTPHeaderField: "Cookie") == "SID=test-sid; __Secure-1PSID=test-psid")
        #expect(recorded.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(recorded.value(forHTTPHeaderField: "Referer") == "https://gemini.google.com/usage")

        for status in [401, 403, 302] {
            await #expect(throws: GeminiWebAdapter.FetchError.authExpired) {
                try await adapter.fetch(
                    cookie: "SID=s\(status)",
                    coordinator: coordinator,
                    send: { req in
                        (Data(), HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                    },
                    now: now
                )
            }
        }

        await #expect(throws: GeminiWebAdapter.FetchError.httpStatus(500)) {
            try await adapter.fetch(
                cookie: "SID=s500",
                coordinator: coordinator,
                send: { req in
                    (Data(), HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!)
                },
                now: now
            )
        }

        do {
            _ = try await adapter.fetch(
                cookie: "SID=s429",
                coordinator: coordinator,
                send: { req in
                    (Data("{}".utf8), HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!)
                },
                now: now
            )
            Issue.record("expected rate limit")
        } catch let failure as ProviderRequestFailure {
            #expect(failure.isRateLimited)
            #expect(failure.retryAt == now.addingTimeInterval(60))
        }
    }

    @Test func recordMappingRoundTripsGeminiWebSnapshot() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let original = try GeminiWebAdapter().parse(
            data: fixture("gemini_web_usage_sample"),
            now: now
        )
        let record = try RecordMapping.makeRecord(from: original)
        #expect(record.recordType == "QuotaSnapshot")
        #expect(record.recordID.recordName == "snapshot-gemini")
        let restored = try RecordMapping.snapshot(from: record)
        #expect(restored.tool == original.tool)
        #expect(restored.plan == original.plan)
        #expect(restored.confidence == original.confidence)
        #expect(restored.collectedBy == original.collectedBy)
        #expect(restored.source == original.source)
        #expect(restored.updatedAt == original.updatedAt)

        let restoredFiveHour = try #require(restored.window(.fiveHour))
        let originalFiveHour = try #require(original.window(.fiveHour))
        #expect(restoredFiveHour == originalFiveHour)

        // RecordMapping encodes QuotaWindow dates with standard .iso8601 (whole-second precision).
        let restoredSevenDay = try #require(restored.window(.sevenDay))
        let originalSevenDay = try #require(original.window(.sevenDay))
        #expect(restoredSevenDay.usedPercent == originalSevenDay.usedPercent)
        #expect(abs(try #require(restoredSevenDay.resetsAt).timeIntervalSince(try #require(originalSevenDay.resetsAt))) < 1)
    }
}

private actor WebRequestRecorder {
    private var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
    func first() -> URLRequest? { requests.first }
}
