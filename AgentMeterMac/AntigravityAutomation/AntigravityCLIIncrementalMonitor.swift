import Foundation
import AgentMeterCore
import CryptoKit

struct AntigravityMonitorScan: Sendable {
    var checkpoint: AntigravityMonitorCheckpoint
    var filesRead = 0
    var bytesRead = 0
    var incomplete = false
    var directoryAvailable = false
}

struct AntigravityCLIIncrementalMonitor: Sendable {
    var bytesPerFile = 512 * 1024
    var bytesPerPoll = 4 * 1024 * 1024
    var entryLimit = 20_000
    var maxFiles = 200
    var baselineModelScanBytes: UInt64 = 64 * 1024

    func scan(_ checkpoint: AntigravityMonitorCheckpoint, now: Date) -> AntigravityMonitorScan {
        var result = AntigravityMonitorScan(checkpoint: checkpoint)
        let manager = FileManager.default
        let homeURL = URL(fileURLWithPath: checkpoint.homePath, isDirectory: true)
        let brainDirectory = homeURL.appendingPathComponent("brain", isDirectory: true)
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey
        ]

        guard let root = try? brainDirectory.resourceValues(forKeys: keys),
              root.isDirectory == true,
              root.isSymbolicLink != true else {
            for cursor in checkpoint.cursors.values {
                result.checkpoint.queue.invalidate(conversationID: cursor.conversationID, at: now)
            }
            return result
        }
        result.directoryAvailable = true

        guard let entries = try? manager.contentsOfDirectory(
            at: brainDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            result.incomplete = true
            return result
        }

        var files: [(url: URL, conversationID: String, modifiedAt: Date)] = []
        var count = 0
        for entry in entries {
            count += 1
            if count > entryLimit || Task.isCancelled {
                result.incomplete = true
                break
            }
            guard let dirValues = try? entry.resourceValues(forKeys: keys),
                  dirValues.isDirectory == true,
                  dirValues.isSymbolicLink != true else { continue }
            let conversationID = entry.lastPathComponent
            guard UUID(uuidString: conversationID) != nil else { continue }
            let transcriptURL = entry.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let fileValues = try? transcriptURL.resourceValues(forKeys: keys),
                  fileValues.isRegularFile == true,
                  fileValues.isSymbolicLink != true else { continue }
            files.append((transcriptURL, conversationID, fileValues.contentModificationDate ?? .distantPast))
            files.sort {
                $0.modifiedAt == $1.modifiedAt ? $0.url.path < $1.url.path : $0.modifiedAt > $1.modifiedAt
            }
            if files.count > maxFiles {
                files.removeLast()
                result.incomplete = true
            }
        }

        let selected = Set(files.map { $0.url.path })
        for (path, cursor) in checkpoint.cursors where !selected.contains(path) {
            result.checkpoint.queue.invalidate(conversationID: cursor.conversationID, at: now)
            result.checkpoint.cursors.removeValue(forKey: path)
        }

        for item in files {
            if Task.isCancelled || result.bytesRead + bytesPerFile > bytesPerPoll {
                result.incomplete = true
                break
            }
            do {
                let attributes = try manager.attributesOfItem(atPath: item.url.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
                    result.incomplete = true
                    continue
                }
                let handle = try FileHandle(forReadingFrom: item.url)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                var cursor = result.checkpoint.cursors[item.url.path]
                var replaced = cursor.map { $0.fileID != inode || size < $0.offset } ?? false
                if !replaced, let previous = cursor, let digest = previous.anchorDigest {
                    let observed = try anchor(handle, offset: previous.offset)
                    result.bytesRead += observed.bytes
                    replaced = observed.digest != digest
                }
                if replaced, let previous = cursor {
                    result.checkpoint.queue.invalidate(conversationID: previous.conversationID, at: now)
                    cursor = nil
                }
                if cursor == nil {
                    let baseline = !checkpoint.baselineComplete || replaced
                    var discard = false
                    if baseline && size > 0 {
                        try handle.seek(toOffset: size - 1)
                        discard = try handle.read(upToCount: 1)?.last != 10
                    }
                    let seededModel = baseline ? seedLastModel(handle: handle, size: size, bytesRead: &result.bytesRead) : nil
                    cursor = .init(
                        fileID: inode,
                        offset: baseline ? size : 0,
                        discardUntilNewline: discard,
                        conversationID: item.conversationID,
                        lastModelName: seededModel
                    )
                }
                guard var current = cursor else { continue }
                if current.offset < size {
                    let readLimit = min(bytesPerFile, bytesPerPoll - result.bytesRead - 64)
                    guard readLimit > 0 else {
                        result.incomplete = true
                        break
                    }
                    try handle.seek(toOffset: current.offset)
                    let data = try handle.read(upToCount: readLimit) ?? Data()
                    result.bytesRead += data.count
                    result.filesRead += 1
                    consume(data, homeURL: homeURL, cursor: &current, result: &result, now: now)
                    if current.offset < size {
                        result.incomplete = true
                    }
                }
                let savedAnchor = try anchor(handle, offset: current.offset)
                result.bytesRead += savedAnchor.bytes
                current.anchorDigest = savedAnchor.digest
                result.checkpoint.cursors[item.url.path] = current
            } catch {
                result.incomplete = true
                if let cursor = result.checkpoint.cursors[item.url.path] {
                    result.checkpoint.queue.invalidate(conversationID: cursor.conversationID, at: now)
                }
            }
        }

        result.checkpoint.baselineComplete = true
        return result
    }

    private func seedLastModel(handle: FileHandle, size: UInt64, bytesRead: inout Int) -> String? {
        guard size > 0 else { return nil }
        let start = size > baselineModelScanBytes ? size - baselineModelScanBytes : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(size - start)) else { return nil }
        bytesRead += data.count
        var lines = data.split(separator: 10, omittingEmptySubsequences: true)
        if start > 0, !lines.isEmpty {
            lines.removeFirst()
        }
        for line in lines.reversed() {
            if let model = AntigravityCLISessionEventParser.extractModelName(from: Data(line)) {
                return model
            }
        }
        return nil
    }

    private func consume(
        _ data: Data,
        homeURL: URL,
        cursor: inout AntigravityMonitorCheckpoint.Cursor,
        result: inout AntigravityMonitorScan,
        now: Date
    ) {
        var start = data.startIndex
        if cursor.discardUntilNewline {
            guard let end = data.firstIndex(of: 10) else {
                cursor.offset += UInt64(data.count)
                result.incomplete = true
                return
            }
            start = data.index(after: end)
            cursor.offset += UInt64(start - data.startIndex)
            cursor.discardUntilNewline = false
        }

        while start < data.endIndex, let end = data[start...].firstIndex(of: 10) {
            let line = Data(data[start..<end])
            if let event = AntigravityCLISessionEventParser.parse(
                line,
                cursor: cursor,
                since: result.checkpoint.monitoringSince,
                now: now
            ) {
                switch event {
                case .quotaBlocked(let rawCandidate):
                    if cursor.lastProgressAt.map({ rawCandidate.detectedAt <= $0 }) != true {
                        if result.checkpoint.queue.candidates.count < 500 {
                            let summary = try? AntigravityCLISummaryIndex.read(
                                home: homeURL,
                                conversationID: rawCandidate.conversationID
                            )
                            let enriched = AntigravityResumeCandidate(
                                conversationID: rawCandidate.conversationID,
                                failedStepIndex: rawCandidate.failedStepIndex,
                                detectedAt: rawCandidate.detectedAt,
                                projectName: summary?.projectName,
                                workspacePath: summary?.workspacePath,
                                modelName: rawCandidate.modelName ?? cursor.lastModelName
                            )
                            result.checkpoint.queue.insert(enriched)
                        } else {
                            result.incomplete = true
                        }
                    }
                case .progressed(let conversationID, let at, _, let model):
                    if let model, !model.isEmpty {
                        cursor.lastModelName = model
                    }
                    cursor.lastProgressAt = max(cursor.lastProgressAt ?? .distantPast, at)
                    result.checkpoint.queue.invalidate(conversationID: conversationID, at: at)
                }
            } else if !line.isEmpty && (try? JSONSerialization.jsonObject(with: line)) == nil {
                result.incomplete = true
            }
            let next = data.index(after: end)
            cursor.offset += UInt64(next - start)
            start = next
        }

        if start == data.startIndex && data.count == bytesPerFile {
            cursor.offset += UInt64(data.count)
            cursor.discardUntilNewline = true
            result.incomplete = true
        }
    }

    private func anchor(_ handle: FileHandle, offset: UInt64) throws -> (digest: String, bytes: Int) {
        let size = Int(min(64, offset))
        try handle.seek(toOffset: offset - UInt64(size))
        let data = try handle.read(upToCount: size) ?? Data()
        return (SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), data.count)
    }
}
