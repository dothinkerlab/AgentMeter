import AgentMeterCore
import Darwin
import XCTest
@testable import AgentMeter

@MainActor
final class AntigravityResumeCoordinatorTests: XCTestCase {
    private let conversationID = "33333333-3333-3333-3333-333333333333"
    private let geminiDescription = "Models within this group: Gemini 4 Neon, Gemini 4 Carbon"

    func testWaitsOnFiveHourOrWeeklyThenLaunchesOnceAndObservesProgress() async throws {
        let env = try makeEnvironment()
        var currentNow = Date(timeIntervalSince1970: 1_796_000_000)
        let fiveHourReset = currentNow.addingTimeInterval(3600)
        let weeklyReset = currentNow.addingTimeInterval(86_400)

        let quotaBox = QuotaBox(
            makeQuota(gemini5h: 0.0, gemini5hReset: fiveHourReset, geminiWeekly: 0.67, geminiWeeklyReset: weeklyReset, now: currentNow)
        )
        let coordinator = makeCoordinator(env: env, now: { currentNow }, quotaBox: quotaBox)
        coordinator.setEnabled(true, now: currentNow)
        await coordinator.poll(now: currentNow)

        // Append a new quota failure after baseline.
        currentNow = currentNow.addingTimeInterval(10)
        quotaBox.set(makeQuota(gemini5h: 0.0, gemini5hReset: fiveHourReset, geminiWeekly: 0.67, geminiWeeklyReset: weeklyReset, now: currentNow))
        try appendQuotaFailure(transcript: env.transcript, stepIndex: 2, at: currentNow)

        await coordinator.poll(now: currentNow)
        XCTAssertEqual(coordinator.pending.count, 1)
        let candidate = try XCTUnwrap(coordinator.pending.first)
        XCTAssertEqual(coordinator.checks[candidate.id], .waiting(fiveHourReset.addingTimeInterval(20)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.markerFile.path))

        // Weekly 0% with 5H 100% must keep waiting on weekly reset.
        currentNow = fiveHourReset.addingTimeInterval(25)
        quotaBox.set(makeQuota(gemini5h: 1.0, gemini5hReset: currentNow.addingTimeInterval(18_000), geminiWeekly: 0.0, geminiWeeklyReset: weeklyReset, now: currentNow))
        await coordinator.checkPending(now: currentNow)
        XCTAssertEqual(coordinator.checks[candidate.id], .waiting(weeklyReset.addingTimeInterval(20)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.markerFile.path))

        // Both buckets > 0% triggers single launch and observes appended progress.
        currentNow = weeklyReset.addingTimeInterval(25)
        quotaBox.set(makeQuota(gemini5h: 1.0, gemini5hReset: currentNow.addingTimeInterval(18_000), geminiWeekly: 1.0, geminiWeeklyReset: currentNow.addingTimeInterval(600_000), now: currentNow))
        await coordinator.checkPending(now: currentNow)

        XCTAssertTrue(FileManager.default.fileExists(atPath: env.markerFile.path))
        XCTAssertEqual(coordinator.candidates.first?.state, .observed)
        XCTAssertTrue(coordinator.pending.isEmpty)
        let launches = try String(contentsOf: env.markerFile, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(launches.count, 1)
        XCTAssertTrue(launches[0].contains(conversationID))
    }

    func testLockedPresenceBlocksLaunchAndRestartRecoversInFlightToUncertain() async throws {
        let env = try makeEnvironment()
        var currentNow = Date(timeIntervalSince1970: 1_796_000_000)
        let quotaBox = QuotaBox(
            makeQuota(gemini5h: 0.9, gemini5hReset: currentNow.addingTimeInterval(3600), geminiWeekly: 0.8, geminiWeeklyReset: currentNow.addingTimeInterval(86_400), now: currentNow)
        )

        let lockBox = LockBox(unlocked: false)
        let coordinator = makeCoordinator(env: env, now: { currentNow }, quotaBox: quotaBox, isUnlocked: { lockBox.unlocked })
        coordinator.setEnabled(true, now: currentNow)
        await coordinator.poll(now: currentNow)

        currentNow = currentNow.addingTimeInterval(10)
        quotaBox.set(makeQuota(gemini5h: 0.9, gemini5hReset: currentNow.addingTimeInterval(3600), geminiWeekly: 0.8, geminiWeeklyReset: currentNow.addingTimeInterval(86_400), now: currentNow))
        try appendQuotaFailure(transcript: env.transcript, stepIndex: 2, at: currentNow)

        await coordinator.poll(now: currentNow)
        let candidate = try XCTUnwrap(coordinator.pending.first)
        XCTAssertEqual(coordinator.checks[candidate.id], .blocked(.sessionLocked))
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.markerFile.path))

        // Persist an in-flight `submitted` checkpoint and ensure restart recovers to `.uncertain` without relaunch.
        var saved = try XCTUnwrap(AntigravityMonitorCheckpointStore(url: env.storeURL).load())
        XCTAssertTrue(saved.queue.beginLocalAttempt(id: candidate.id))
        saved.queue.recordSubmitted(id: candidate.id)
        try AntigravityMonitorCheckpointStore(url: env.storeURL).save(saved)

        lockBox.unlocked = true
        let restarted = makeCoordinator(env: env, now: { currentNow.addingTimeInterval(120) }, quotaBox: quotaBox, isUnlocked: { lockBox.unlocked })
        await restarted.poll(now: currentNow.addingTimeInterval(120))
        XCTAssertEqual(restarted.candidates.first?.state, .uncertain)
        XCTAssertTrue(restarted.pending.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.markerFile.path))
    }

    private struct TestEnv {
        let root: URL
        let home: URL
        let workspace: URL
        let transcript: URL
        let storeURL: URL
        let attemptsURL: URL
        let fakeAgy: URL
        let markerFile: URL
        let defaults: UserDefaults
    }

    private func makeEnvironment() throws -> TestEnv {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-coord-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("cli-home", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let transcript = AntigravityCLILocalPaths.transcriptURL(home: home, conversationID: conversationID)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)

        let baseTS = isoString(Date(timeIntervalSince1970: 1_795_999_900))
        let baseline = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\(baseTS)","content":"init"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(baseTS)","model":"gemini-4-neon-high","content":"ready"}

        """
        try Data(baseline.utf8).write(to: transcript)

        let markerFile = root.appendingPathComponent("launched.log")
        let fakeAgy = root.appendingPathComponent("fake-agy.sh")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(markerFile.path)"
        printf '{"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-16T00:00:00Z","content":"继续"}\\n' >> "\(transcript.path)"
        printf '{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-16T00:00:01Z","model":"gemini-4-neon-high","content":"ok"}\\n' >> "\(transcript.path)"
        exit 0
        """
        try Data(script.utf8).write(to: fakeAgy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let suite = "AntigravityResumeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        return TestEnv(
            root: root,
            home: home,
            workspace: workspace,
            transcript: transcript,
            storeURL: root.appendingPathComponent("state/checkpoint.json"),
            attemptsURL: root.appendingPathComponent("state/attempts", isDirectory: true),
            fakeAgy: fakeAgy,
            markerFile: markerFile,
            defaults: defaults
        )
    }

    private func makeCoordinator(
        env: TestEnv,
        now: @escaping () -> Date,
        quotaBox: QuotaBox,
        isUnlocked: @escaping @Sendable () -> Bool = { true }
    ) -> AntigravityResumeCoordinator {
        let workspacePath = env.workspace.standardizedFileURL.path
        let convID = conversationID
        let fakeAgy = env.fakeAgy
        return AntigravityResumeCoordinator(
            defaults: env.defaults,
            home: env.home,
            storeURL: env.storeURL,
            attemptsDirectory: env.attemptsURL,
            now: now,
            notificationsEnabled: false,
            fetchQuota: { quotaBox.value },
            resolveExecutable: { fakeAgy },
            readSummary: { _, id in
                XCTAssertEqual(id, convID)
                return AntigravityCLISummaryRecord(
                    conversationID: id,
                    stepCount: 3,
                    workspacePath: workspacePath,
                    projectName: "workspace",
                    isIdle: true,
                    isArchived: false,
                    isTopLevel: true,
                    lastModifiedTime: now()
                )
            },
            isUnlocked: { _, _ in isUnlocked() },
            sender: AntigravityCLIResumeController(observationDuration: 5, pollInterval: 0.05)
        )
    }

    private func appendQuotaFailure(transcript: URL, stepIndex: Int, at date: Date) throws {
        let line = """
        {"step_index":\(stepIndex),"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"RESOURCE_EXHAUSTED (code 429): 5-hour quota exceeded","created_at":"\(isoString(date))"}

        """
        let handle = try FileHandle(forWritingTo: transcript)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }

    private func makeQuota(
        gemini5h: Double,
        gemini5hReset: Date,
        geminiWeekly: Double,
        geminiWeeklyReset: Date,
        now: Date
    ) -> MacAntigravityQuota {
        MacAntigravityQuota(
            groups: [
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
                    description: "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                    buckets: [
                        .init(id: "3p-weekly", name: "Weekly Limit Remaining", window: "weekly", remainingFraction: 1.0, resetsAt: nil),
                        .init(id: "3p-5h", name: "Five Hour Limit Remaining", window: "5h", remainingFraction: 1.0, resetsAt: nil)
                    ]
                )
            ],
            updatedAt: now
        )
    }

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

private final class QuotaBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: MacAntigravityQuota
    init(_ value: MacAntigravityQuota) { self.storage = value }
    var value: MacAntigravityQuota { lock.lock(); defer { lock.unlock() }; return storage }
    func set(_ value: MacAntigravityQuota) { lock.lock(); defer { lock.unlock() }; storage = value }
}

private final class LockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Bool
    init(unlocked: Bool) { self.storage = unlocked }
    var unlocked: Bool {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
}
