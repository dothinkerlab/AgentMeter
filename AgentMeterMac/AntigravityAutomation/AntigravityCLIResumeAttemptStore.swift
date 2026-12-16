import Foundation
import CryptoKit
import Darwin

/// Exclusive creation makes duplicate resume launches fail closed across app restarts.
/// Corrupt or existing attempt files are retained and block automatic retry.
struct AntigravityCLIResumeAttemptStore: Sendable {
    struct Summary: Identifiable, Sendable, Equatable {
        let id: String
        let conversationID: String
        let failedStepIndex: Int
        let state: String
        let pid: Int32?
        let modifiedAt: Date
    }

    private struct Record: Codable {
        let conversationID: String
        let failedStepIndex: Int
        let state: String
        let pid: Int32?
        let updatedAt: TimeInterval
    }

    let directory: URL
    static let standard = Self(directory: AntigravityCLILocalPaths.attempts)

    func file(for key: String) -> URL {
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".json")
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
                      record.failedStepIndex >= 0,
                      file(for: "\(record.conversationID):\(record.failedStepIndex)").lastPathComponent == url.lastPathComponent,
                      ["attempting", "submitted", "observed", "uncertain"].contains(record.state) else {
                    throw AntigravityCLIQueueError.storage
                }
                records.append(
                    Summary(
                        id: url.lastPathComponent,
                        conversationID: record.conversationID,
                        failedStepIndex: record.failedStepIndex,
                        state: record.state,
                        pid: record.pid,
                        modifiedAt: values.contentModificationDate ?? .distantPast
                    )
                )
            } catch {
                unreadable = true
            }
        }
        return (Array(records.sorted { $0.modifiedAt > $1.modifiedAt }.prefix(5)), unreadable, truncated)
    }

    func reserve(_ target: AntigravityCLIQueueTarget, now: Date = Date()) throws -> FileHandle {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let fd = open(file(for: target.key).path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw errno == EEXIST ? AntigravityCLIQueueError.duplicate : .storage
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try record(handle, target: target, state: "attempting", pid: nil, now: now)
            return handle
        } catch {
            try? handle.close()
            throw error
        }
    }

    func record(
        _ handle: FileHandle,
        target: AntigravityCLIQueueTarget,
        state: String,
        pid: Int32?,
        now: Date = Date()
    ) throws {
        let payload = Record(
            conversationID: target.conversationID,
            failedStepIndex: target.failedStepIndex,
            state: state,
            pid: pid,
            updatedAt: now.timeIntervalSince1970
        )
        let data = try JSONEncoder().encode(payload)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
    }
}
