import Foundation
import AgentMeterCore

enum AntigravityObservedSessionEvent: Equatable {
    case quotaBlocked(AntigravityResumeCandidate)
    case progressed(conversationID: String, at: Date, stepIndex: Int, model: String?)
}

enum AntigravityCLISessionEventParser {
    private static let transientRejectionMarkers = [
        "code 503",
        "unavailable",
        "no capacity available",
        "unauthenticated",
        "code 401",
        "code 403",
        "certificate has expired"
    ]

    private static let directQuotaMarkers = [
        "resource_exhausted",
        "resource has been exhausted",
        "usage limit",
        "5-hour limit",
        "weekly limit",
        "rate limit exceeded"
    ]

    private static let quotaQualifiers = [
        "exceeded",
        "exhausted",
        "reached",
        "limit",
        "depleted",
        "reset"
    ]

    private static let http429Markers = [
        "code 429",
        "http 429",
        "status 429",
        "(429)"
    ]

    private static let modelFallbackRegex = try? NSRegularExpression(
        pattern: #"model\s+([a-zA-Z0-9._-]+)"#,
        options: [.caseInsensitive]
    )

    static func isQuotaExhaustedError(_ message: String) -> Bool {
        let lowercased = message.lowercased()
        if transientRejectionMarkers.contains(where: { lowercased.contains($0) }) {
            return false
        }
        if directQuotaMarkers.contains(where: { lowercased.contains($0) }) {
            return true
        }
        if lowercased.contains("quota") && quotaQualifiers.contains(where: { lowercased.contains($0) }) {
            return true
        }
        return http429Markers.contains(where: { lowercased.contains($0) })
    }

    static func extractModelName(from data: Data) -> String? {
        guard let object = json(data),
              let type = object["type"] as? String else { return nil }
        if type == "PLANNER_RESPONSE", let model = cleanModel(object["model"]) {
            return model
        }
        if type == "ERROR_MESSAGE", let error = object["error"] as? String {
            return extractModelFromError(error)
        }
        return nil
    }

    static func extractModelFromError(_ message: String) -> String? {
        guard let regex = modelFallbackRegex else { return nil }
        let range = NSRange(message.startIndex..., in: message)
        guard let match = regex.firstMatch(in: message, range: range),
              let capture = Range(match.range(at: 1), in: message) else { return nil }
        let candidate = String(message[capture]).trimmingCharacters(in: CharacterSet(charactersIn: ".,:;\"'()[]"))
        guard !candidate.isEmpty, candidate.utf8.count <= 128 else { return nil }
        return candidate
    }

    static func parse(
        _ data: Data,
        cursor: AntigravityMonitorCheckpoint.Cursor,
        since: Date,
        now: Date
    ) -> AntigravityObservedSessionEvent? {
        guard let object = json(data),
              let stepIndex = parseStepIndex(object["step_index"]),
              let type = object["type"] as? String,
              let timestamp = object["created_at"] as? String,
              let at = parseDate(timestamp),
              at >= since, at <= now else { return nil }

        if type == "ERROR_MESSAGE" {
            let error = (object["error"] as? String) ?? ""
            if isQuotaExhaustedError(error) {
                let model = cursor.lastModelName ?? extractModelFromError(error)
                let candidate = AntigravityResumeCandidate(
                    conversationID: cursor.conversationID,
                    failedStepIndex: stepIndex,
                    detectedAt: at,
                    projectName: nil,
                    workspacePath: nil,
                    modelName: model
                )
                return .quotaBlocked(candidate)
            }
            return .progressed(conversationID: cursor.conversationID, at: at, stepIndex: stepIndex, model: nil)
        }

        if type == "PLANNER_RESPONSE" {
            return .progressed(
                conversationID: cursor.conversationID,
                at: at,
                stepIndex: stepIndex,
                model: cleanModel(object["model"])
            )
        }

        return .progressed(conversationID: cursor.conversationID, at: at, stepIndex: stepIndex, model: nil)
    }

    static func parseObservationRecord(_ data: Data) -> (stepIndex: Int, type: String, isError: Bool)? {
        guard let object = json(data),
              let stepIndex = parseStepIndex(object["step_index"]),
              let type = object["type"] as? String else { return nil }
        return (stepIndex, type, type == "ERROR_MESSAGE")
    }

    static func parseQuotaFailureLine(_ data: Data, now: Date) -> (stepIndex: Int, at: Date, model: String?)? {
        guard let object = json(data),
              let stepIndex = parseStepIndex(object["step_index"]),
              object["type"] as? String == "ERROR_MESSAGE",
              let error = object["error"] as? String,
              isQuotaExhaustedError(error),
              let timestamp = object["created_at"] as? String,
              let at = parseDate(timestamp),
              at <= now else { return nil }
        return (stepIndex, at, extractModelFromError(error))
    }

    private static func json(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func parseStepIndex(_ value: Any?) -> Int? {
        if let int = value as? Int, int >= 0 { return int }
        if let number = value as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID(),
           floor(number.doubleValue) == number.doubleValue,
           number.doubleValue >= 0 {
            return number.intValue
        }
        return nil
    }

    private static func cleanModel(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128 else { return nil }
        return trimmed
    }

    static func parseDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

enum AntigravityCLIQueueError: Error, Equatable {
    case invalidSource
    case duplicate
    case storage
    case process
    case uncertain
}

/// Captures exact tail evidence of a quota-failed Antigravity CLI transcript.
struct AntigravityCLIQueueTarget: Sendable, Equatable {
    let conversationID: String
    let failedStepIndex: Int
    let failedAt: Date
    let modelName: String?
    let source: URL
    let size: UInt64
    let fileID: UInt64
    let tail: Data

    var key: String { "\(conversationID):\(failedStepIndex)" }

    static func read(transcriptURL: URL, conversationID: String, now: Date = Date()) throws -> Self {
        guard UUID(uuidString: conversationID) != nil else {
            throw AntigravityCLIQueueError.invalidSource
        }
        let values = try transcriptURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw AntigravityCLIQueueError.invalidSource
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: transcriptURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let inode = attributes[.systemFileNumber] as? NSNumber else {
            throw AntigravityCLIQueueError.invalidSource
        }
        let handle = try FileHandle(forReadingFrom: transcriptURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > 0 else { throw AntigravityCLIQueueError.invalidSource }

        let start = size > 512 * 1024 ? size - 512 * 1024 : 0
        try handle.seek(toOffset: start)
        let tail = try handle.read(upToCount: 512 * 1024) ?? Data()
        guard UInt64(tail.count) == size - start, tail.last == 10 else {
            throw AntigravityCLIQueueError.invalidSource
        }

        var lines = tail.dropLast().split(separator: 10, omittingEmptySubsequences: false)
        if start > 0, !lines.isEmpty {
            lines.removeFirst()
        }
        guard let lastNonEmpty = lines.reversed().first(where: { !$0.isEmpty }),
              let failure = AntigravityCLISessionEventParser.parseQuotaFailureLine(Data(lastNonEmpty), now: now) else {
            throw AntigravityCLIQueueError.invalidSource
        }

        var resolvedModel = failure.model
        if resolvedModel == nil {
            for line in lines.reversed() where !line.isEmpty {
                if let model = AntigravityCLISessionEventParser.extractModelName(from: Data(line)) {
                    resolvedModel = model
                    break
                }
            }
        }

        return Self(
            conversationID: conversationID,
            failedStepIndex: failure.stepIndex,
            failedAt: failure.at,
            modelName: resolvedModel,
            source: transcriptURL,
            size: size,
            fileID: inode.uint64Value,
            tail: tail
        )
    }

    func revalidate(now: Date = Date()) throws {
        let latest = try Self.read(transcriptURL: source, conversationID: conversationID, now: now)
        guard latest.failedStepIndex == failedStepIndex,
              latest.size == size,
              latest.fileID == fileID,
              latest.tail == tail else {
            throw AntigravityCLIQueueError.invalidSource
        }
    }
}
