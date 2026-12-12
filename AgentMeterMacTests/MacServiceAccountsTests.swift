import AgentMeterCore
import XCTest
@testable import AgentMeter

@MainActor
final class MacServiceAccountsTests: XCTestCase {
    func testTwoLoginsKeepIndependentFactsAcrossRefreshPauseAndRelaunch() async throws {
        let suite = "AccountTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? ProviderCredentialStore.delete(kind: .serviceAccounts, service: suite)
        }
        var called: [UUID] = []
        let accounts = ServiceAccounts(storage: suite, defaults: defaults, distributes: false) { row, _ in
            called.append(row.id)
            if row.key == "expired-fixture" { throw URLError(.notConnectedToInternet) }
            var fact = row.display
            fact.apply(.init(tool: .claudeCode, plan: nil, windows: [.init(usedPercent: 42, resetsAt: nil, kind: .weekly)],
                             confidence: .fresh, source: "fixture", updatedAt: Date()))
            return fact
        }
        XCTAssertFalse(accounts.enabled)
        accounts.setEnabled(true, hasPro: false)
        let work = ServiceAccountRecord(display: .init(name: "工作", provider: "claudeCode", device: .mac), key: "test-key")
        var personal = ServiceAccountRecord(display: .init(name: "个人", provider: "claudeCode", device: .mac), key: "expired-fixture")
        let lastSuccess = Date(timeIntervalSince1970: 1000)
        personal.display.apply(.init(tool: .claudeCode, plan: nil, windows: [.init(usedPercent: 9, resetsAt: nil, kind: .weekly)],
                                     confidence: .fresh, source: "fixture", updatedAt: lastSuccess))
        try accounts.append(work)
        try accounts.append(personal)
        await accounts.refresh(work.id)
        XCTAssertEqual(called, [work.id])
        XCTAssertEqual(accounts.displays.last, personal.display)
        await accounts.refresh(personal.id)
        XCTAssertEqual(accounts.displays.last?.confidence, .stale)
        XCTAssertEqual(accounts.displays.last?.updatedAt, lastSuccess)
        XCTAssertEqual(accounts.displays.first?.windows.first?.remainingPercent, 58)
        try accounts.rename(personal.id, to: "Personal")
        accounts.setEnabled(false, hasPro: false)
        await accounts.refreshAll(.manual)
        XCTAssertTrue(accounts.displays.isEmpty)
        XCTAssertEqual(called, [work.id, personal.id])
        let restored = ServiceAccounts(storage: suite, defaults: defaults, distributes: false)
        restored.setEnabled(true, hasPro: false)
        XCTAssertEqual(restored.displays.map(\.id), [work.id, personal.id])
        XCTAssertEqual(restored.records.last?.key, personal.key)
        try restored.remove(work.id)
        XCTAssertEqual(restored.displays.map(\.name), ["Personal"])
    }

    func testDeletingWhileRefreshingCannotRestoreTheAccount() async throws {
        let suite = "AccountTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? ProviderCredentialStore.delete(kind: .serviceAccounts, service: suite)
        }
        var continuation: CheckedContinuation<ServiceAccountDisplay, Never>?
        let accounts = ServiceAccounts(storage: suite, defaults: defaults, distributes: false) { _, _ in
            await withCheckedContinuation { continuation = $0 }
        }
        accounts.setEnabled(true, hasPro: false)
        let row = ServiceAccountRecord(display: .init(name: "A", provider: "claudeCode", device: .mac))
        try accounts.append(row)
        let running = Task { await accounts.refresh(row.id) }
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(5)) }
        let suspended = try XCTUnwrap(continuation)
        try accounts.remove(row.id)
        suspended.resume(returning: row.display)
        await running.value
        XCTAssertTrue(accounts.records.isEmpty)
    }

    func testAntigravityMultiAccountIsListedPersistedAndValidatesForCloudSync() async throws {
        let suite = "AccountTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? ProviderCredentialStore.delete(kind: .serviceAccounts, service: suite)
        }
        XCTAssertTrue(ServiceAccounts.providers.contains("antigravity"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let accounts = ServiceAccounts(storage: suite, defaults: defaults, distributes: false) { row, _ in
            var fact = row.display
            fact.apply(QuotaSnapshot(
                tool: .antigravity,
                plan: nil,
                windows: [
                    .init(
                        usedPercent: 25,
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
            return fact
        }
        accounts.setEnabled(true, hasPro: false)
        let work = ServiceAccountRecord(
            display: .init(name: "Work", provider: "antigravity", device: .mac),
            secondary: "/tmp/antigravity-work"
        )
        XCTAssertEqual(work.display.providerName, "Google Antigravity")
        try accounts.append(work)
        await accounts.refresh(work.id)
        XCTAssertEqual(accounts.displays.first?.confidence, .fresh)
        XCTAssertEqual(accounts.displays.first?.windows.first?.antigravityBucket?.id, "gemini-5h")

        let restored = ServiceAccounts(storage: suite, defaults: defaults, distributes: false)
        XCTAssertEqual(restored.displays.map(\.id), [work.id])
        XCTAssertEqual(restored.records.first?.secondary, "/tmp/antigravity-work")

        let catalog = try ServiceAccountCloud.Catalog(revision: now, accounts: restored.displays)
        try catalog.validate()
    }
}
