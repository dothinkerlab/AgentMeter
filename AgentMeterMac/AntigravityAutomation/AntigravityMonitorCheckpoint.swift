import Foundation
import AgentMeterCore
import Darwin

struct AntigravityMonitorCheckpoint: Codable, Sendable, Equatable {
    struct Cursor: Codable, Sendable, Equatable {
        var fileID: UInt64
        var offset: UInt64
        var discardUntilNewline: Bool
        var conversationID: String
        var lastModelName: String?
        var lastProgressAt: Date?
        var anchorDigest: String?
    }

    var version = 1
    var homePath: String
    var monitoringSince: Date
    var baselineComplete = false
    var cursors: [String: Cursor] = [:]
    var queue = AntigravityResumeQueue()
    var notifications: AntigravityResumeNotificationLedger?
}

/// One atomic file commits candidates and read offsets together. Never stores transcript content.
struct AntigravityMonitorCheckpointStore {
    let url: URL
    enum StoreError: Error { case invalid, writeFailed }

    func load() throws -> AntigravityMonitorCheckpoint? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 4 * 1024 * 1024 else {
            throw StoreError.invalid
        }
        let checkpoint = try JSONDecoder().decode(AntigravityMonitorCheckpoint.self, from: Data(contentsOf: url))
        guard checkpoint.version == 1,
              checkpoint.cursors.count <= 200,
              checkpoint.queue.candidates.count <= 500,
              checkpoint.monitoringSince.timeIntervalSince1970.isFinite else {
            throw StoreError.invalid
        }
        return checkpoint
    }

    func save(_ checkpoint: AntigravityMonitorCheckpoint) throws {
        let data = try JSONEncoder().encode(checkpoint)
        guard data.count <= 4 * 1024 * 1024 else { throw StoreError.invalid }
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError.writeFailed
        }
        defer { try? manager.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        guard rename(temporary.path, url.path) == 0 else { throw StoreError.writeFailed }
    }
}

enum AntigravityCLILocalPaths {
    static var home: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
    }

    static var checkpoint: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentMeter/AntigravityAutomation/checkpoint.json")
    }

    static var attempts: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AgentMeter/AntigravityAutomation/resume-attempts", isDirectory: true)
    }

    static func transcriptURL(home: URL, conversationID: String) -> URL {
        home.appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }
}
