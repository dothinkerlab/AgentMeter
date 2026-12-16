import Foundation
import Darwin
import SQLite3

struct AntigravityCLISummaryRecord: Sendable, Equatable {
    let conversationID: String
    let stepCount: Int
    let workspacePath: String?
    let projectName: String?
    let isIdle: Bool
    let isArchived: Bool
    let isTopLevel: Bool
    let lastModifiedTime: Date?

    /// `conversation_summaries.step_count` is a 1-based count of steps, while transcript `step_index` is 0-based.
    var latestStepIndex: Int { stepCount - 1 }
}

enum AntigravityCLISummaryIndex {
    enum ReadError: Error { case unavailable }

    static func read(home: URL, conversationID: String) throws -> AntigravityCLISummaryRecord {
        guard UUID(uuidString: conversationID) != nil else { throw ReadError.unavailable }
        let url = home.appendingPathComponent("conversation_summaries.db")
        return try AntigravityReadOnlySQLite.read(at: url) { database in
            try query(database: database, conversationID: conversationID)
        }
    }

    private static func query(database: OpaquePointer, conversationID: String) throws -> AntigravityCLISummaryRecord {
        var statement: OpaquePointer?
        let sql = """
        SELECT step_count, last_modified_time, workspace_uris, status, parent_conversation_id, not_fully_idle, killed
        FROM conversation_summaries
        WHERE conversation_id = ?
        LIMIT 1
        """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ReadError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, conversationID, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            throw ReadError.unavailable
        }

        let stepCount = Int(sqlite3_column_int64(statement, 0))
        let rawModified = sqlite3_column_text(statement, 1).map { String(cString: $0) }
        let rawWorkspaceURIs = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
        let status = sqlite3_column_text(statement, 3).map { String(cString: $0) } ?? ""
        let parentConversationID = sqlite3_column_text(statement, 4).map { String(cString: $0) } ?? ""
        let notFullyIdle = sqlite3_column_int64(statement, 5)
        let killed = sqlite3_column_int64(statement, 6)

        let isArchived = try queryArchived(database: database, conversationID: conversationID)
        let workspacePath = parseFirstWorkspacePath(from: rawWorkspaceURIs)
        let projectName = workspacePath.map {
            String(URL(fileURLWithPath: $0).lastPathComponent.prefix(128))
        }

        return AntigravityCLISummaryRecord(
            conversationID: conversationID,
            stepCount: stepCount,
            workspacePath: workspacePath,
            projectName: (projectName?.isEmpty == false) ? projectName : nil,
            isIdle: status == "CASCADE_RUN_STATUS_IDLE" && notFullyIdle == 0 && killed == 0,
            isArchived: isArchived,
            isTopLevel: parentConversationID.isEmpty,
            lastModifiedTime: rawModified.flatMap(parseSQLiteTimestamp)
        )
    }

    private static func queryArchived(database: OpaquePointer, conversationID: String) throws -> Bool {
        var statement: OpaquePointer?
        let sql = "SELECT COALESCE(MAX(archived), 0) FROM conversations_fts WHERE conversation_id = ?"
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ReadError.unavailable
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(statement, 1, conversationID, -1, transient) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            throw ReadError.unavailable
        }
        return sqlite3_column_int64(statement, 0) != 0
    }

    static func parseFirstWorkspacePath(from rawJSON: String) -> String? {
        guard let data = rawJSON.data(using: .utf8),
              let values = (try? JSONSerialization.jsonObject(with: data)) as? [String] else {
            return nil
        }
        for value in values {
            if let url = URL(string: value), url.isFileURL {
                let path = url.standardizedFileURL.path
                if !path.isEmpty { return path }
            }
            if value.hasPrefix("/") {
                return URL(fileURLWithPath: value).standardizedFileURL.path
            }
        }
        return nil
    }

    private static func parseSQLiteTimestamp(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: raw) { return date }

        let normalized = raw.replacingOccurrences(of: " ", with: "T")
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: normalized) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: normalized) { return date }

        // Handle Go time string format like "2026-12-12 15:26:52.870566+00:00".
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for pattern in ["yyyy-MM-dd HH:mm:ss.SSSSSSZZZZZ", "yyyy-MM-dd HH:mm:ssZZZZZ", "yyyy-MM-dd HH:mm:ss.SSSZZZZZ"] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }
}

enum AntigravityCLIPresenceLock {
    static func isUnlocked(home: URL, conversationID: String) -> Bool {
        guard UUID(uuidString: conversationID) != nil else { return false }
        let url = home.appendingPathComponent("presence", isDirectory: true)
            .appendingPathComponent(conversationID + ".lock")
        var info = stat()
        if lstat(url.path, &info) != 0 {
            return errno == ENOENT
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return false }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return true
        }
        return false
    }
}

/// Self-contained read-only SQLite snapshot reader for `conversation_summaries.db`.
private enum AntigravityReadOnlySQLite {
    static func read<T>(at url: URL, query: (OpaquePointer) throws -> T) throws -> T {
        if try journalsAbsent(at: url) {
            return try readCheckpoint(at: url, query: query)
        }
        do {
            return try withConnection(at: url, immutable: false, query: query)
        } catch AntigravityCLISummaryIndex.ReadError.unavailable {
            guard try journalsAbsent(at: url) else {
                throw AntigravityCLISummaryIndex.ReadError.unavailable
            }
            return try readCheckpoint(at: url, query: query)
        }
    }

    private static func journalsAbsent(at url: URL) throws -> Bool {
        for suffix in ["-wal", "-journal"] {
            var info = stat()
            if lstat(url.path + suffix, &info) == 0 { return false }
            guard errno == ENOENT else { throw AntigravityCLISummaryIndex.ReadError.unavailable }
        }
        return true
    }

    private static func readCheckpoint<T>(at url: URL, query: (OpaquePointer) throws -> T) throws -> T {
        do {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw AntigravityCLISummaryIndex.ReadError.unavailable }
            let source = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? source.close() }
            let version = try FileVersion.read(fd: fd)

            func revalidate() throws {
                guard try journalsAbsent(at: url),
                      try FileVersion.read(fd: fd) == version,
                      try FileVersion.read(url: url) == version else {
                    throw AntigravityCLISummaryIndex.ReadError.unavailable
                }
            }
            try revalidate()

            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentMeter-agy-db-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let snapshot = directory.appendingPathComponent("summaries.sqlite")
            guard FileManager.default.createFile(atPath: snapshot.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
                throw AntigravityCLISummaryIndex.ReadError.unavailable
            }
            let output = try FileHandle(forWritingTo: snapshot)
            defer { try? output.close() }
            var remaining = version.size
            while remaining > 0 {
                let data = try source.read(upToCount: Int(min(remaining, 1024 * 1024))) ?? Data()
                guard !data.isEmpty else { throw AntigravityCLISummaryIndex.ReadError.unavailable }
                try output.write(contentsOf: data)
                remaining -= Int64(data.count)
            }
            try output.close()
            try revalidate()
            let result = try withConnection(at: snapshot, immutable: true, query: query)
            try revalidate()
            return result
        } catch let error as AntigravityCLISummaryIndex.ReadError {
            throw error
        } catch {
            throw AntigravityCLISummaryIndex.ReadError.unavailable
        }
    }

    private static func withConnection<T>(
        at url: URL,
        immutable: Bool,
        query: (OpaquePointer) throws -> T
    ) throws -> T {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.queryItems = [.init(name: "mode", value: "ro")]
        if immutable {
            components?.queryItems?.append(.init(name: "immutable", value: "1"))
        }
        guard let uri = components?.string else {
            throw AntigravityCLISummaryIndex.ReadError.unavailable
        }
        var database: OpaquePointer?
        guard sqlite3_open_v2(uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let database else {
            if let database { sqlite3_close(database) }
            throw AntigravityCLISummaryIndex.ReadError.unavailable
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 100)
        return try query(database)
    }

    private struct FileVersion: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        private init(_ info: stat) throws {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
                throw AntigravityCLISummaryIndex.ReadError.unavailable
            }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }

        static func read(fd: Int32) throws -> Self {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw AntigravityCLISummaryIndex.ReadError.unavailable }
            return try Self(info)
        }

        static func read(url: URL) throws -> Self {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw AntigravityCLISummaryIndex.ReadError.unavailable }
            return try Self(info)
        }
    }
}
