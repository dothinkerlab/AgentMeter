import XCTest
import AppKit
import SwiftUI
import SweetCookieKit
import AgentMeterCore
@testable import AgentMeter

@MainActor
final class MacPlanPresentationTests: XCTestCase {
    func testOfflineArkSettingsAndQuotaCardRender() async throws {
        let name = "ArkPresentation.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let deps = MacArkPlanController.Dependencies(read: { _ in nil }, write: { _, _ in }, remove: { _ in },
            fetch: { _, _ in throw ArkPlanAdapter.FetchError.transport }, publish: { _ in }, delete: { _ in })
        let controller = MacArkPlanController(defaults: defaults, dependencies: deps)
        try await render(MacArkPlanSettingsView(product: .agent, controller: controller),
                   size: NSSize(width: 720, height: 840), name: "agentmeter-ark-settings")
        let windows: [QuotaWindow] = [.init(usedPercent: 20, resetsAt: Date().addingTimeInterval(3600), kind: .fiveHour),
            .init(usedPercent: 30, resetsAt: nil, kind: .daily),
            .init(usedPercent: 40, resetsAt: Date().addingTimeInterval(86400), kind: .sevenDay),
            .init(usedPercent: 50, resetsAt: nil, kind: .monthly)]
        let row = ToolRow(name: "Ark Agent Plan", plan: "Large", brand: brand(for: .arkAgent), tool: .arkAgent,
            isStale: true, staleLabel: "Paused", ageText: "10 min ago", warning: nil, windows: windows,
            resetSummary: "", resetCredits: nil, labelFor: { QuotaWindowLabel.string(for: $0, style: .short) })
        try await render(row, size: NSSize(width: 390, height: 310), name: "agentmeter-ark-quota-card")
    }

    func testGeminiMultiModelBucketToolRowRendersAndPreferencesPersist() async throws {
        let suite = "GeminiPresentation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(MacDisplayItemID.gemini.toolKind, .gemini)
        XCTAssertNil(MacDisplayItemID.gemini.manualProvider)
        XCTAssertEqual(MacDisplayItemID.item(for: .gemini), .gemini)
        XCTAssertTrue(MacExtendedProviderPreferences.tools.contains(.gemini))
        XCTAssertFalse(MacExtendedProviderPreferences.isEnabled(.gemini, defaults: defaults))
        MacExtendedProviderPreferences.setEnabled(true, for: .gemini, defaults: defaults)
        XCTAssertTrue(MacExtendedProviderPreferences.isEnabled(.gemini, defaults: defaults))
        MacExtendedProviderPreferences.setEnabled(false, for: .gemini, defaults: defaults)
        XCTAssertFalse(MacExtendedProviderPreferences.isEnabled(.gemini, defaults: defaults))
        XCTAssertTrue(ServiceAccounts.providers.contains("gemini"))

        let issues = MacHealthIssueBuilder.codingIssues(
            item: .gemini,
            outcome: .degraded,
            snapshot: .unknown(tool: .gemini, source: GeminiCLIAdapter.source, reason: .authExpired)
        )
        XCTAssertEqual(issues, [MacHealthIssue(item: .gemini, kind: .collection, reason: .authExpired)])

        let windows: [QuotaWindow] = [
            .init(
                usedPercent: 100,
                resetsAt: Date().addingTimeInterval(3600),
                kind: .modelBucket,
                modelBucket: .init(id: "gemini-3-pro-preview", label: "Gemini 3 Pro", group: "Pro")
            ),
            .init(
                usedPercent: 37.5,
                resetsAt: Date().addingTimeInterval(7200),
                kind: .modelBucket,
                modelBucket: .init(id: "gemini-2.5-pro", label: "Gemini 2.5 Pro", group: "Pro")
            ),
            .init(
                usedPercent: 0,
                resetsAt: nil,
                kind: .modelBucket,
                modelBucket: .init(id: "gemini-2.5-flash", label: "Gemini 2.5 Flash", group: "Flash")
            ),
        ]
        let row = ToolRow(
            name: "Gemini",
            plan: "AI Pro",
            brand: brand(for: .gemini),
            tool: .gemini,
            isStale: false,
            staleLabel: "",
            ageText: "1m ago",
            warning: nil,
            windows: windows,
            resetSummary: "",
            resetCredits: nil,
            labelFor: { QuotaWindowLabel.string(for: $0, style: .short) }
        )
        try await render(row, size: NSSize(width: 320, height: 260), name: "agentmeter-gemini-quota-card")

        let webWindows: [QuotaWindow] = [
            .init(usedPercent: 42.5, resetsAt: Date().addingTimeInterval(3600), kind: .fiveHour),
            .init(usedPercent: 18, resetsAt: Date().addingTimeInterval(5 * 86400), kind: .sevenDay),
        ]
        let webRow = ToolRow(
            name: "Gemini",
            plan: "Pro",
            brand: brand(for: .gemini),
            tool: .gemini,
            isStale: false,
            staleLabel: "",
            ageText: "1m ago",
            warning: nil,
            windows: webWindows,
            resetSummary: "5h 1h0m · 7d 5d0h 后重置",
            resetCredits: nil,
            labelFor: { QuotaWindowLabel.string(for: $0, style: .short) }
        )
        try await render(webRow, size: NSSize(width: 320, height: 180), name: "agentmeter-gemini-web-quota-card")
    }

    func testAntigravityMenuBarRowAndMultiAccountRender() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let quota = MacAntigravityQuota(
            groups: [
                .init(
                    name: "Gemini Models",
                    buckets: [
                        .init(id: "gemini-weekly", name: "Weekly", window: "weekly", remainingFraction: 0.8792, resetsAt: now.addingTimeInterval(4 * 86_400 + 2 * 3_600)),
                        .init(id: "gemini-5h", name: "5-hour", window: nil, remainingFraction: 0.0, resetsAt: now.addingTimeInterval(4 * 3_600 + 12 * 60)),
                    ]
                ),
                .init(
                    name: "Claude and GPT models",
                    buckets: [
                        .init(id: "3p-weekly", name: "Weekly", window: "weekly", remainingFraction: 0.7084, resetsAt: now.addingTimeInterval(5 * 86_400 + 6 * 3_600)),
                        .init(id: "3p-5h", name: "Five Hour Limit Remaining", window: nil, remainingFraction: 0.96, resetsAt: now.addingTimeInterval(3 * 3_600 + 45 * 60)),
                    ]
                ),
            ],
            updatedAt: now.addingTimeInterval(-60)
        )

        let freshRow = MacAntigravityQuotaRow(
            quota: quota,
            failure: nil,
            checking: false,
            ageText: "1 分钟前",
            now: now
        )
        try await render(freshRow, size: NSSize(width: 320, height: 210), name: "agentmeter-antigravity-fresh")

        let staleRow = MacAntigravityQuotaRow(
            quota: quota,
            failure: .timedOut,
            checking: false,
            ageText: "1 分钟前",
            now: now
        )
        try await render(staleRow, size: NSSize(width: 320, height: 270), name: "agentmeter-antigravity-stale")

        var account = ServiceAccountDisplay(name: "Work", provider: "antigravity", device: .mac)
        account.apply(quota.snapshot)
        try await render(ServiceAccountFacts(account: account, now: now), size: NSSize(width: 320, height: 210), name: "agentmeter-antigravity-account")
    }

    func testGeminiChromeCookieScopesExpiryAndPaths() {
        let now = Date()
        func cookie(
            _ name: String,
            domain: String = "gemini.google.com",
            path: String = "/",
            expires: Date? = nil,
            scope: BrowserCookieScope = .hostOnly
        ) -> BrowserCookieRecord {
            .init(
                domain: domain,
                name: name,
                path: path,
                value: "v",
                expires: expires,
                isSecure: true,
                isHTTPOnly: true,
                scope: scope
            )
        }

        let records = [
            cookie("SID", domain: "google.com", path: "/", scope: .domain),
            cookie("__Secure-1PSID", domain: "gemini.google.com", path: "/", scope: .hostOnly),
            cookie("hostPath", domain: "gemini.google.com", path: "/_/BardChatUi", scope: .hostOnly),
            cookie("wrongHost", domain: "mail.google.com", path: "/", scope: .domain),
            cookie("hostOnlyParent", domain: "google.com", path: "/", scope: .hostOnly),
            cookie("wrongPath", domain: "gemini.google.com", path: "/app", scope: .hostOnly),
            cookie("expired", domain: "gemini.google.com", path: "/", expires: now.addingTimeInterval(-10)),
        ]

        let header = MacGeminiChromeImporter.header(records, path: GeminiWebAdapter.queryPath, now: now)
        XCTAssertEqual(header, "hostPath=v; __Secure-1PSID=v; SID=v")
    }

    func testGeminiPreferencesDefaultToWebAutoAndPersistChanges() throws {
        let suite = "GeminiPrefs.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(GeminiPreferences.usageSource(defaults: defaults), .web)
        XCTAssertEqual(GeminiPreferences.cookieSource(defaults: defaults), .auto)

        defaults.set(GeminiUsageSource.cli.rawValue, forKey: GeminiPreferences.usageSourceKey)
        defaults.set(GeminiWebCookieSource.manual.rawValue, forKey: GeminiPreferences.cookieSourceKey)
        XCTAssertEqual(GeminiPreferences.usageSource(defaults: defaults), .cli)
        XCTAssertEqual(GeminiPreferences.cookieSource(defaults: defaults), .manual)
    }
    private func render<V: View>(_ root: V, size: NSSize, name: String) async throws {
        let host = NSHostingView(rootView: root.padding().frame(width: size.width, height: size.height).background(Color.white).environment(\.colorScheme, .light))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(data.count, 1000)
        try data.write(to: URL(fileURLWithPath: "/tmp/\(name).png"))
        window.close()
    }
}
