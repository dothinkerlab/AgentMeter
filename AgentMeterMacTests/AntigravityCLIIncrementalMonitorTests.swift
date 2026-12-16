import AgentMeterCore
import Darwin
import SQLite3
import XCTest
@testable import AgentMeter

final class AntigravityCLIIncrementalMonitorTests: XCTestCase {
    private let conversationID = "22222222-2222-2222-2222-222222222222"
    private let base = Date(timeIntervalSince1970: 1_796_000_000)

    func testBaselineSkipsPreExistingFailureSeedsModelAndDetectsNewFailureAndInvalidation() throws {
        let home = try makeTempHome()
        let workspace = home.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let transcript = AntigravityCLILocalPaths.transcriptURL(home: home, conversationID: conversationID)
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)

        let oldTS = isoString(base.addingTimeInterval(-30))
        let initial = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\(oldTS)","content":"hello"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(oldTS)","model":"gemini-4-neon-high","content":"done"}
        {"step_index":2,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"RESOURCE_EXHAUSTED (code 429): quota exceeded","created_at":"\(oldTS)"}

        """
        try Data(initial.utf8).write(to: transcript)
        try writeSummaryDB(home: home, conversationID: conversationID, stepCount: 3, workspaceURL: workspace)

        let monitor = AntigravityCLIIncrementalMonitor()
        var checkpoint = AntigravityMonitorCheckpoint(homePath: home.standardizedFileURL.path, monitoringSince: base)

        let firstScan = monitor.scan(checkpoint, now: base.addingTimeInterval(1))
        XCTAssertTrue(firstScan.directoryAvailable)
        XCTAssertTrue(firstScan.checkpoint.baselineComplete)
        XCTAssertTrue(firstScan.checkpoint.queue.candidates.isEmpty)
        XCTAssertEqual(firstScan.checkpoint.cursors.count, 1)
        let cursorEntry = try XCTUnwrap(firstScan.checkpoint.cursors.first)
        XCTAssertEqual(
            URL(fileURLWithPath: cursorEntry.key).resolvingSymlinksInPath().path,
            transcript.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(cursorEntry.value.lastModelName, "gemini-4-neon-high")
        checkpoint = firstScan.checkpoint

        let newTS = isoString(base.addingTimeInterval(10))
        let afterFailure = initial + """
        {"step_index":3,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"RESOURCE_EXHAUSTED (code 429): 5-hour quota exceeded","created_at":"\(newTS)"}

        """
        try Data(afterFailure.utf8).write(to: transcript)
        let secondScan = monitor.scan(checkpoint, now: base.addingTimeInterval(15))
        XCTAssertEqual(secondScan.checkpoint.queue.pendingInOrder.count, 1)
        let candidate = try XCTUnwrap(secondScan.checkpoint.queue.pendingInOrder.first)
        XCTAssertEqual(candidate.conversationID, conversationID)
        XCTAssertEqual(candidate.failedStepIndex, 3)
        XCTAssertEqual(candidate.modelName, "gemini-4-neon-high")
        XCTAssertEqual(candidate.workspacePath, workspace.standardizedFileURL.path)
        XCTAssertEqual(candidate.projectName, "workspace")
        checkpoint = secondScan.checkpoint

        // Appending user input invalidates the pending candidate.
        let progressTS = isoString(base.addingTimeInterval(20))
        let afterProgress = afterFailure + """
        {"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\(progressTS)","content":"resume"}

        """
        try Data(afterProgress.utf8).write(to: transcript)
        let thirdScan = monitor.scan(checkpoint, now: base.addingTimeInterval(25))
        XCTAssertTrue(thirdScan.checkpoint.queue.pendingInOrder.isEmpty)
        XCTAssertEqual(thirdScan.checkpoint.queue.candidates.first?.state, .superseded)
        checkpoint = thirdScan.checkpoint

        // Removing the transcript clears the cursor.
        try FileManager.default.removeItem(at: transcript)
        let fourthScan = monitor.scan(checkpoint, now: base.addingTimeInterval(30))
        XCTAssertTrue(fourthScan.checkpoint.cursors.isEmpty)
    }

    func testSummaryIndexConvertsOneBasedStepCountAndReadsArchivedFlag() throws {
        let home = try makeTempHome()
        let workspace = home.appendingPathComponent("my-project", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try writeSummaryDB(home: home, conversationID: conversationID, stepCount: 4, workspaceURL: workspace, archived: 1)

        let summary = try AntigravityCLISummaryIndex.read(home: home, conversationID: conversationID)
        XCTAssertEqual(summary.stepCount, 4)
        XCTAssertEqual(summary.latestStepIndex, 3)
        XCTAssertEqual(summary.workspacePath, workspace.standardizedFileURL.path)
        XCTAssertEqual(summary.projectName, "my-project")
        XCTAssertTrue(summary.isIdle)
        XCTAssertTrue(summary.isArchived)
        XCTAssertTrue(summary.isTopLevel)
    }

    func testPresenceLockReportsLockedWhileFlockHeldAndUnlockedAfterRelease() throws {
        let home = try makeTempHome()
        let presenceDir = home.appendingPathComponent("presence", isDirectory: true)
        try FileManager.default.createDirectory(at: presenceDir, withIntermediateDirectories: true)
        let lockURL = presenceDir.appendingPathComponent(conversationID + ".lock")

        // Absent lock file means unlocked.
        XCTAssertTrue(AntigravityCLIPresenceLock.isUnlocked(home: home, conversationID: conversationID))

        FileManager.default.createFile(atPath: lockURL.path, contents: Data())
        XCTAssertTrue(AntigravityCLIPresenceLock.isUnlocked(home: home, conversationID: conversationID))

        let fd = Darwin.open(lockURL.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertFalse(AntigravityCLIPresenceLock.isUnlocked(home: home, conversationID: conversationID))

        flock(fd, LOCK_UN)
        Darwin.close(fd)
        XCTAssertTrue(AntigravityCLIPresenceLock.isUnlocked(home: home, conversationID: conversationID))
    }

    private func makeTempHome() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agy-monitor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeSummaryDB(
        home: URL,
        conversationID: String,
        stepCount: Int,
        workspaceURL: URL,
        status: String = "CASCADE_RUN_STATUS_IDLE",
        parentConversationID: String = "",
        archived: Int = 0
    ) throws {
        let dbURL = home.appendingPathComponent("conversation_summaries.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            step_count INTEGER NOT NULL DEFAULT 0,
            last_modified_time TEXT NOT NULL,
            workspace_uris TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT '',
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            not_fully_idle INTEGER NOT NULL DEFAULT 0,
            killed INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE conversations_fts (
            conversation_id TEXT,
            archived INTEGER NOT NULL DEFAULT 0
        );
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        let uriJSON = "[\"\(workspaceURL.standardizedFileURL.absoluteString)\"]"
        var insert: OpaquePointer?
        let sql = "INSERT INTO conversation_summaries VALUES (?, ?, '2026-12-12 15:26:52.870566+00:00', ?, ?, ?, 0, 0);"
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &insert, nil), SQLITE_OK)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(insert, 1, conversationID, -1, transient)
        sqlite3_bind_int64(insert, 2, Int64(stepCount))
        sqlite3_bind_text(insert, 3, uriJSON, -1, transient)
        sqlite3_bind_text(insert, 4, status, -1, transient)
        sqlite3_bind_text(insert, 5, parentConversationID, -1, transient)
        XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
        sqlite3_finalize(insert)

        var ftsInsert: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO conversations_fts VALUES (?, ?);", -1, &ftsInsert, nil), SQLITE_OK)
        sqlite3_bind_text(ftsInsert, 1, conversationID, -1, transient)
        sqlite3_bind_int64(ftsInsert, 2, Int64(archived))
        XCTAssertEqual(sqlite3_step(ftsInsert), SQLITE_DONE)
        sqlite3_finalize(ftsInsert)
    }

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
