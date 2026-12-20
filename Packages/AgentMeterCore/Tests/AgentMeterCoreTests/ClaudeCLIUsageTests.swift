#if os(macOS)
import Foundation
import Testing
@testable import AgentMeterCore

private actor CLIQuotaStore: QuotaStore {
    var saved: QuotaSnapshot?
    func save(_ snapshot: QuotaSnapshot) { saved = snapshot }
    func fetch(tool: ToolKind) -> QuotaSnapshot? { saved }
}

struct ClaudeCLIUsageTests {
    private func json(_ text: String, replacing: [String: Any] = [:]) throws -> Data {
        var fields: [String: Any] = [
            "local_command": "usage", "subtype": "success", "is_error": false,
            "num_turns": 0, "total_cost_usd": 0, "result": text,
        ]
        fields.merge(replacing) { _, new in new }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    @Test func parsesUsageAndRoundTripsWithoutContactingCloudKit() throws {
        let body = """
        Current session: 8.5% used · resets 1:30am (Asia/Shanghai)
        Current week (all models): 64% left · resets Jan 3 at 3pm (Asia/Shanghai)
        Current week (Fable): 19% used · resets Jan 3 at 3pm (Asia/Shanghai)

        What's contributing to your limits usage?
        Examples 99% used
        """
        let format = ISO8601DateFormatter()
        let now = try #require(format.date(from: "2026-12-31T15:00:00Z"))
        let snapshot = try ClaudeCLIUsage.parse(json(body), now: now)
        #expect(snapshot.source == "claude_cli_usage")
        #expect(snapshot.windows.count == 3)
        #expect(snapshot.window(.fiveHour)?.remainingPercent == 91.5)
        #expect(snapshot.window(.fiveHour)?.resetsAt == format.date(from: "2026-12-31T17:30:00Z"))
        #expect(snapshot.window(.sevenDay)?.usedPercent == 36)
        #expect(snapshot.window(.sevenDay)?.resetsAt == format.date(from: "2027-01-03T07:00:00Z"))
        #expect(snapshot.window(.modelBucket)?.modelBucket?.id == "claude-fable-week")
        let record = try RecordMapping.makeRecord(from: snapshot)
        #expect(record.recordID == RecordMapping.recordID(for: .claudeCode))
        let restored = try RecordMapping.snapshot(from: record)
        #expect(restored == snapshot)
    }

    @Test func weeklyOnlyDoesNotInventASessionOrResetTime() throws {
        let body = """
        Current week (all models): 12% used · resets unknown
        Current week (Sonnet only): 91% used
        Current week (Opus): 100% used
        """
        let snapshot = try ClaudeCLIUsage.parse(json(body))
        #expect(snapshot.window(.fiveHour) == nil)
        #expect(snapshot.window(.sevenDay)?.resetsAt == nil)
        #expect(snapshot.window(.sevenDaySonnet)?.usedPercent == 91)
        #expect(snapshot.window(.sevenDayOpus)?.remainingPercent == 0)
        #expect(snapshot.tightestWindow?.remainingPercent == 88)
    }

    @Test func rejectsAmbiguousOrNonlocalReports() throws {
        let valid = "Current session: 0% used"
        for body in ["Usage: 0 input, 0 output", "Current week (Fable): 42% used",
                     "Current week: 101% used", "Current session: ?% used", valid + "\n" + valid] {
            let data = try json(body)
            #expect(throws: ClaudeCLIUsage.Failure.invalidReport) { try ClaudeCLIUsage.parse(data) }
        }
        for field in [["local_command": "another"], ["num_turns": 1], ["total_cost_usd": 0.01],
                      ["is_error": true], ["subtype": "error"]] as [[String: Any]] {
            let data = try json(valid, replacing: field)
            #expect(throws: ClaudeCLIUsage.Failure.invalidReport) { try ClaudeCLIUsage.parse(data) }
        }
    }

    @Test func neverReadsCredentialsEvenOnFailure() async throws {
        let store = CLIQuotaStore()
        let fresh = try ClaudeCLIUsage.parse(json("Current session: 15% used"))
        let deny: QuotaCollector.CredentialsProvider = { _ in
            Issue.record("Unexpected Keychain fallback")
            throw ClaudeCLIUsage.Failure.unavailable
        }
        let success = QuotaCollector(store: store, claudeUsage: { fresh }, credentials: deny)
        let first = await success.collect(tool: .claudeCode)
        #expect(first.snapshot == fresh)
        for failure in [ClaudeCLIUsage.Failure.notInstalled, .untrustedBinary, .launch, .timeout,
                        .notSignedIn, .outputLimit, .unavailable, .invalidReport] {
            let collector = QuotaCollector(store: store, claudeUsage: { throw failure }, credentials: deny)
            let result = await collector.collect(tool: .claudeCode)
            if failure == .notInstalled {
                #expect(result.outcome == .skipped)
                #expect(await store.saved == fresh)
            } else {
                #expect(result.outcome == .degraded)
                #expect(result.snapshot?.confidence == .stale)
                #expect(result.snapshot?.updatedAt == fresh.updatedAt)
                #expect(result.snapshot?.windows == fresh.windows)
            }
        }
    }

    @Test func limitsChildRuntimeAndOutput() async {
        let slow = Process()
        slow.executableURL = URL(fileURLWithPath: "/bin/sleep")
        slow.arguments = ["4"]
        await #expect(throws: ClaudeCLIUsage.Failure.timeout) {
            try await ClaudeCLIUsage.run(slow, timeout: .milliseconds(100))
        }
        let noisy = Process()
        noisy.executableURL = URL(fileURLWithPath: "/usr/bin/yes")
        await #expect(throws: ClaudeCLIUsage.Failure.outputLimit) { try await ClaudeCLIUsage.run(noisy) }
    }
}
#endif
