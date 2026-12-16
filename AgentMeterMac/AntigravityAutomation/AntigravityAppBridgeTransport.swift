import Foundation
import CryptoKit
import Darwin
import AgentMeterCore

struct AntigravityAppTranscriptFingerprint: Equatable, Sendable {
    static let tailBytes = 4096

    let path: String
    let size: Int64
    let fileID: UInt64
    let tailSHA256: String

    static func compute(at path: String, allowedRoot: URL) -> Self? {
        guard path.hasPrefix("/") else { return nil }
        let rootPath = allowedRoot.appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath().path + "/"
        let fileURL = URL(fileURLWithPath: path)
        guard fileURL.resolvingSymlinksInPath().path.hasPrefix(rootPath) else { return nil }

        var info = stat()
        guard lstat(path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        let size = Int64(info.st_size)
        let inode = UInt64(info.st_ino)
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let start = max(0, size - Int64(tailBytes))
        do {
            try handle.seek(toOffset: UInt64(start))
            let tail = try handle.read(upToCount: tailBytes) ?? Data()
            let digest = SHA256.hash(data: tail).map { String(format: "%02x", $0) }.joined()
            return Self(path: path, size: size, fileID: inode, tailSHA256: digest)
        } catch {
            return nil
        }
    }

    func matches(path: String, size: Int64?, fileID: UInt64?, tailSHA256: String?, allowedRoot: URL) -> Bool {
        guard let size, let fileID, let tailSHA256,
              let current = Self.compute(at: path, allowedRoot: allowedRoot) else {
            return false
        }
        return current.size == size && current.fileID == fileID && current.tailSHA256 == tailSHA256
    }

    static func verify(
        path: String?,
        size: Int64?,
        fileID: UInt64?,
        tailSHA256: String?,
        allowedRoot: URL
    ) -> Bool {
        guard let path, let size, let fileID, let tailSHA256,
              let current = compute(at: path, allowedRoot: allowedRoot) else {
            return false
        }
        return current.size == size && current.fileID == fileID && current.tailSHA256 == tailSHA256
    }
}

struct AntigravityAppResumeAttemptStore: Sendable {
    struct Summary: Identifiable, Sendable, Equatable {
        let id: String
        let conversationID: String
        let state: String
        let detail: String?
        let modifiedAt: Date
    }

    private struct Record: Codable {
        let attemptID: String
        let conversationID: String
        let key: String
        let state: String
        let detail: String?
        let updatedAt: TimeInterval
    }

    let directory: URL

    static var standard: Self {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentMeter/AntigravityAppAutomation/resume-attempts", isDirectory: true)
        return Self(directory: dir)
    }

    static func key(for candidate: AntigravityAppResumeCandidate) -> String {
        "\(candidate.conversationID):\(candidate.transcriptSize ?? -1):\(candidate.transcriptTailSHA256 ?? candidate.eventID)"
    }

    static func attemptID(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func file(for key: String) -> URL {
        directory.appendingPathComponent(Self.attemptID(for: key) + ".json")
    }

    func reserve(candidate: AntigravityAppResumeCandidate, now: Date = Date()) throws -> (attemptID: String, handle: FileHandle) {
        let key = Self.key(for: candidate)
        let attemptID = Self.attemptID(for: key)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(file(for: key).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw errno == EEXIST ? AntigravityCLIQueueError.duplicate : .storage
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "attempting", detail: nil, now: now)
            return (attemptID, handle)
        } catch {
            try? handle.close()
            throw error
        }
    }

    func record(
        _ handle: FileHandle,
        attemptID: String,
        conversationID: String,
        key: String,
        state: String,
        detail: String?,
        now: Date = Date()
    ) throws {
        let payload = Record(
            attemptID: attemptID,
            conversationID: conversationID,
            key: key,
            state: state,
            detail: detail,
            updatedAt: now.timeIntervalSince1970
        )
        let data = try JSONEncoder().encode(payload)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
    }

    func recent() -> (records: [Summary], unreadable: Bool, truncated: Bool) {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return ([], false, false)
        }
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else {
            return ([], true, false)
        }
        var records: [Summary] = []
        var unreadable = false
        var count = 0
        var truncated = false
        for case let url as URL in enumerator {
            count += 1
            if count > 500 {
                truncated = true
                break
            }
            guard url.pathExtension == "json" else { continue }
            do {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
                guard values.isRegularFile == true,
                      values.isSymbolicLink != true,
                      let size = values.fileSize,
                      size <= 8192 else {
                    throw AntigravityCLIQueueError.storage
                }
                let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
                guard UUID(uuidString: record.conversationID) != nil,
                      Self.attemptID(for: record.key) + ".json" == url.lastPathComponent,
                      ["attempting", "submitted", "observed", "blocked", "uncertain"].contains(record.state) else {
                    throw AntigravityCLIQueueError.storage
                }
                records.append(
                    Summary(
                        id: url.lastPathComponent,
                        conversationID: record.conversationID,
                        state: record.state,
                        detail: record.detail,
                        modifiedAt: values.contentModificationDate ?? .distantPast
                    )
                )
            } catch {
                unreadable = true
            }
        }
        return (Array(records.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(5)), unreadable, truncated)
    }
}

@MainActor
final class AntigravityAppBridgeSender: ObservableObject {
    static let resumePrompt = "继续"

    @Published private(set) var busy = false
    @Published private(set) var message = ""

    enum Outcome: Equatable {
        case observed
        case blocked(AntigravityAppResumeBlockReason)
        case uncertain(String?)
        case deferred
    }

    private let paths: AntigravityAppBridgePaths
    private let receiptTimeout: TimeInterval
    private let observationDuration: TimeInterval
    private let pollInterval: TimeInterval

    init(
        paths: AntigravityAppBridgePaths = .standard,
        receiptTimeout: TimeInterval = 15,
        observationDuration: TimeInterval = 60,
        pollInterval: TimeInterval = 0.25
    ) {
        self.paths = paths
        self.receiptTimeout = max(0.2, receiptTimeout)
        self.observationDuration = max(0.1, observationDuration)
        self.pollInterval = max(0.02, pollInterval)
    }

    func send(
        candidate: AntigravityAppResumeCandidate,
        store: AntigravityAppResumeAttemptStore,
        now: @escaping () -> Date = Date.init,
        authorize: @escaping @MainActor () throws -> Void = {},
        onSubmitted: @escaping @MainActor () -> Void = {}
    ) async -> Outcome {
        guard !busy else { return .deferred }
        guard let transcriptPath = candidate.transcriptPath,
              let expectedSize = candidate.transcriptSize,
              let expectedInode = candidate.transcriptFileID,
              let expectedDigest = candidate.transcriptTailSHA256 else {
            message = AntigravityAppResumeBlockReason.sourceUnavailable.message
            return .blocked(.sourceUnavailable)
        }
        guard AntigravityAppTranscriptFingerprint.verify(
            path: transcriptPath,
            size: expectedSize,
            fileID: expectedInode,
            tailSHA256: expectedDigest,
            allowedRoot: paths.appDataDirectory
        ) else {
            message = AntigravityAppResumeBlockReason.sessionChanged.message
            return .blocked(.sessionChanged)
        }

        busy = true
        defer { busy = false }

        do {
            try authorize()
        } catch {
            message = L10n.string("发送前条件已变化，已保留等待会话，未写入桥接队列。")
            return .deferred
        }

        let key = AntigravityAppResumeAttemptStore.key(for: candidate)
        let reserved: (attemptID: String, handle: FileHandle)
        do {
            reserved = try store.reserve(candidate: candidate, now: now())
        } catch AntigravityCLIQueueError.duplicate {
            message = AntigravityAppResumeBlockReason.previousAttempt.message
            return .uncertain(AntigravityAppResumeBlockReason.previousAttempt.message)
        } catch {
            message = L10n.string("无法保存桌面版恢复尝试记录，已取消发送。")
            return .deferred
        }

        let attemptID = reserved.attemptID
        let handle = reserved.handle
        defer { try? handle.close() }

        let requestTime = now().timeIntervalSince1970
        let request = AntigravityAppOutboxRequest(
            version: 1,
            attemptID: attemptID,
            conversationID: candidate.conversationID,
            prompt: Self.resumePrompt,
            expectedTranscriptPath: transcriptPath,
            expectedTranscriptSize: expectedSize,
            expectedTranscriptFileID: expectedInode,
            expectedTranscriptTailSHA256: expectedDigest,
            createdAt: requestTime,
            expiresAt: requestTime + max(60, receiptTimeout * 2),
            skipTranscriptCheck: false
        )

        do {
            try Self.writeAtomicJSON(request, to: paths.outboxDirectory.appendingPathComponent("\(attemptID).json"))
        } catch {
            try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "uncertain", detail: "outbox write failed", now: now())
            message = L10n.string("无法写入伴生桥接队列，结果待确认。")
            return .uncertain(message)
        }

        message = L10n.string("已写入伴生桥接队列，等待 Sidecar 回执…")
        guard let receipt = await Self.waitForReceipt(
            attemptID: attemptID,
            receiptsDirectory: paths.receiptsDirectory,
            timeout: receiptTimeout,
            pollInterval: pollInterval
        ) else {
            try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "uncertain", detail: "receipt timeout", now: now())
            message = L10n.string("等待 Sidecar 回执超时，结果待确认；不会自动重试。")
            return .uncertain(message)
        }

        if receipt.status == "blocked" {
            let reason = Self.mapBlockedReason(receipt.reason)
            try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "blocked", detail: receipt.detail ?? receipt.reason, now: now())
            message = reason.message
            return .blocked(reason)
        }

        guard receipt.status == "submitted" else {
            let detail = receipt.detail ?? receipt.reason
            try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "uncertain", detail: detail, now: now())
            message = detail.map { L10n.format("Sidecar 投递未成功（%@），不会自动重试。", $0) }
                ?? L10n.string("Sidecar 投递未成功，不会自动重试。")
            return .uncertain(detail)
        }

        try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "submitted", detail: receipt.detail, now: now())
        onSubmitted()
        message = L10n.string("Sidecar 已提交消息，正在观察原会话变化…")

        let observed = await Self.observeTranscriptChange(
            path: transcriptPath,
            initialSize: expectedSize,
            initialFileID: expectedInode,
            initialDigest: expectedDigest,
            allowedRoot: paths.appDataDirectory,
            duration: observationDuration,
            pollInterval: pollInterval
        )

        if observed {
            try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "observed", detail: receipt.detail, now: now())
            message = L10n.string("已通过伴生插件提交，并观察到原桌面版会话记录更新。")
            return .observed
        } else {
            try? store.record(handle, attemptID: attemptID, conversationID: candidate.conversationID, key: key, state: "uncertain", detail: "observation timeout", now: now())
            message = L10n.string("Sidecar 已提交消息，但未在观察窗口内确认会话继续运行。请查看 Antigravity App，不会自动重试。")
            return .uncertain(message)
        }
    }

    func sendDiagnosticTest(
        conversationID: String,
        prompt: String,
        now: @escaping () -> Date = Date.init
    ) async -> AntigravityAppBridgeReceipt? {
        guard UUID(uuidString: conversationID) != nil else { return nil }
        let attemptID = "poc-\(UUID().uuidString)"
        let createdAt = now().timeIntervalSince1970
        let request = AntigravityAppOutboxRequest(
            version: 1,
            attemptID: attemptID,
            conversationID: conversationID,
            prompt: prompt.isEmpty ? "继续" : prompt,
            expectedTranscriptPath: nil,
            expectedTranscriptSize: nil,
            expectedTranscriptFileID: nil,
            expectedTranscriptTailSHA256: nil,
            createdAt: createdAt,
            expiresAt: createdAt + max(60, receiptTimeout * 2),
            skipTranscriptCheck: true
        )
        do {
            try Self.writeAtomicJSON(request, to: paths.outboxDirectory.appendingPathComponent("\(attemptID).json"))
        } catch {
            return nil
        }
        return await Self.waitForReceipt(
            attemptID: attemptID,
            receiptsDirectory: paths.receiptsDirectory,
            timeout: receiptTimeout,
            pollInterval: pollInterval
        )
    }

    private static func mapBlockedReason(_ raw: String?) -> AntigravityAppResumeBlockReason {
        switch raw {
        case "sessionArchived": return .sessionArchived
        case "sessionActive": return .sessionActive
        case "sessionChanged": return .sessionChanged
        case "previousAttempt": return .previousAttempt
        default: return .sendFailed
        }
    }

    private static func writeAtomicJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let manager = FileManager.default
        let dir = url.deletingLastPathComponent()
        try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(value)
        let temp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AntigravityCLIQueueError.storage
        }
        defer { try? manager.removeItem(at: temp) }
        let handle = try FileHandle(forWritingTo: temp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(temp.path, url.path) == 0 else {
            throw AntigravityCLIQueueError.storage
        }
    }

    nonisolated private static func waitForReceipt(
        attemptID: String,
        receiptsDirectory: URL,
        timeout: TimeInterval,
        pollInterval: TimeInterval
    ) async -> AntigravityAppBridgeReceipt? {
        let receiptURL = receiptsDirectory.appendingPathComponent("\(attemptID).json")
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let data = try? Data(contentsOf: receiptURL),
               let receipt = try? JSONDecoder().decode(AntigravityAppBridgeReceipt.self, from: data) {
                return receipt
            }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        return nil
    }

    nonisolated private static func observeTranscriptChange(
        path: String,
        initialSize: Int64,
        initialFileID: UInt64,
        initialDigest: String,
        allowedRoot: URL,
        duration: TimeInterval,
        pollInterval: TimeInterval
    ) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + duration
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let current = AntigravityAppTranscriptFingerprint.compute(at: path, allowedRoot: allowedRoot) {
                if current.fileID != initialFileID {
                    return false
                }
                if current.size > initialSize || current.tailSHA256 != initialDigest {
                    return !Self.appendedTailOnlyError(path: path, initialSize: initialSize)
                }
            }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
        return false
    }

    nonisolated private static func appendedTailOnlyError(path: String, initialSize: Int64) -> Bool {
        guard initialSize >= 0,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return false
        }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(initialSize))) != nil,
              let chunk = try? handle.read(upToCount: 64 * 1024),
              !chunk.isEmpty else {
            return false
        }
        let lines = chunk.split(separator: 10, omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return false }
        var sawNonError = false
        var sawError = false
        for line in lines {
            if let record = AntigravityCLISessionEventParser.parseObservationRecord(Data(line)) {
                if record.isError {
                    sawError = true
                } else {
                    sawNonError = true
                }
            }
        }
        return sawError && !sawNonError
    }
}
