import AgentMeterCore
import XCTest
@testable import AgentMeter

final class AntigravityCLISessionEventParserTests: XCTestCase {
    private let conversationID = "11111111-1111-1111-1111-111111111111"
    private let base = Date(timeIntervalSince1970: 1_796_000_000)

    func testClassifiesGenuineQuotaErrorsAndRejectsTransient503OrAuth() {
        XCTAssertTrue(AntigravityCLISessionEventParser.isQuotaExhaustedError("RESOURCE_EXHAUSTED: 5-hour quota exceeded"))
        XCTAssertTrue(AntigravityCLISessionEventParser.isQuotaExhaustedError("API error (attempt 1): HTTP 429: Resource has been exhausted (e.g. check quota)"))
        XCTAssertTrue(AntigravityCLISessionEventParser.isQuotaExhaustedError("Weekly limit reached for model gemini-4-neon"))
        XCTAssertTrue(AntigravityCLISessionEventParser.isQuotaExhaustedError("Rate limit exceeded (code 429)"))
        XCTAssertTrue(AntigravityCLISessionEventParser.isQuotaExhaustedError("Your quota has been depleted until reset"))

        // Real 503 observed in Antigravity CLI transcripts must NOT be treated as quota exhaustion.
        XCTAssertFalse(AntigravityCLISessionEventParser.isQuotaExhaustedError(
            "API error (attempt 1): UNAVAILABLE (code 503): No capacity available for model gemini-3.8-flash-high on the server"
        ))
        XCTAssertFalse(AntigravityCLISessionEventParser.isQuotaExhaustedError("UNAUTHENTICATED (code 401): please sign in"))
        XCTAssertFalse(AntigravityCLISessionEventParser.isQuotaExhaustedError("PERMISSION_DENIED (code 403): forbidden"))
        XCTAssertFalse(AntigravityCLISessionEventParser.isQuotaExhaustedError("certificate has expired"))
        XCTAssertFalse(AntigravityCLISessionEventParser.isQuotaExhaustedError("network connection reset by peer"))
    }

    func testParsesTranscriptLinesAndUsesModelFallbackFromCursorOrError() {
        let cursor = AntigravityMonitorCheckpoint.Cursor(
            fileID: 1,
            offset: 0,
            discardUntilNewline: false,
            conversationID: conversationID,
            lastModelName: "gemini-4-neon-high"
        )
        let since = base.addingTimeInterval(-60)
        let now = base.addingTimeInterval(60)
        let ts = isoString(base)

        let plannerLine = Data("""
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(ts)","model":"gemini-4-neon-high","content":"hi"}
        """.utf8)
        XCTAssertEqual(
            AntigravityCLISessionEventParser.parse(plannerLine, cursor: cursor, since: since, now: now),
            .progressed(conversationID: conversationID, at: base, stepIndex: 1, model: "gemini-4-neon-high")
        )

        let quotaLine = Data("""
        {"step_index":2,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"RESOURCE_EXHAUSTED (code 429): 5-hour quota exceeded","created_at":"\(ts)"}
        """.utf8)
        if case .quotaBlocked(let candidate) = AntigravityCLISessionEventParser.parse(quotaLine, cursor: cursor, since: since, now: now) {
            XCTAssertEqual(candidate.conversationID, conversationID)
            XCTAssertEqual(candidate.failedStepIndex, 2)
            XCTAssertEqual(candidate.modelName, "gemini-4-neon-high")
        } else {
            XCTFail("Expected quotaBlocked candidate")
        }

        let noModelCursor = AntigravityMonitorCheckpoint.Cursor(
            fileID: 1,
            offset: 0,
            discardUntilNewline: false,
            conversationID: conversationID,
            lastModelName: nil
        )
        let quotaWithModelInError = Data("""
        {"step_index":2,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"RESOURCE_EXHAUSTED (code 429) for model gemini-4-carbon-high","created_at":"\(ts)"}
        """.utf8)
        if case .quotaBlocked(let candidate) = AntigravityCLISessionEventParser.parse(quotaWithModelInError, cursor: noModelCursor, since: since, now: now) {
            XCTAssertEqual(candidate.modelName, "gemini-4-carbon-high")
        } else {
            XCTFail("Expected model fallback extraction from error text")
        }

        let transient503 = Data("""
        {"step_index":2,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"API error (attempt 1): UNAVAILABLE (code 503): No capacity available for model gemini-3.8-flash-high on the server","created_at":"\(ts)"}
        """.utf8)
        XCTAssertEqual(
            AntigravityCLISessionEventParser.parse(transient503, cursor: cursor, since: since, now: now),
            .progressed(conversationID: conversationID, at: base, stepIndex: 2, model: nil)
        )
    }

    func testQueueTargetReadsAndRevalidatesAgainstAppendedOrReplacedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-parser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("transcript.jsonl")
        let ts = isoString(base)
        let content = """
        {"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\(ts)","content":"work"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(ts)","model":"gemini-4-neon-high","content":"ok"}
        {"step_index":2,"source":"SYSTEM","type":"ERROR_MESSAGE","status":"DONE","error":"RESOURCE_EXHAUSTED (code 429): 5-hour quota exceeded","created_at":"\(ts)"}

        """
        try Data(content.utf8).write(to: file)

        let target = try AntigravityCLIQueueTarget.read(transcriptURL: file, conversationID: conversationID, now: base.addingTimeInterval(10))
        XCTAssertEqual(target.failedStepIndex, 2)
        XCTAssertEqual(target.modelName, "gemini-4-neon-high")
        XCTAssertNoThrow(try target.revalidate(now: base.addingTimeInterval(15)))

        let appended = content + """
        {"step_index":3,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"\(ts)","content":"manual"}

        """
        try Data(appended.utf8).write(to: file)
        XCTAssertThrowsError(try target.revalidate(now: base.addingTimeInterval(15)))

        // Atomic replace with identical content changes inode and must fail revalidation.
        let replacement = dir.appendingPathComponent("replacement.jsonl")
        try Data(content.utf8).write(to: replacement)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: replacement, to: file)
        XCTAssertThrowsError(try target.revalidate(now: base.addingTimeInterval(15)))
    }

    private func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
