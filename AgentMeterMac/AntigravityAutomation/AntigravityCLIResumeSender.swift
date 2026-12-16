import Foundation
import AgentMeterCore

enum AntigravityCLIResumeSender {
    static let resumePrompt = "继续"

    static func arguments(conversationID: String) -> [String] {
        ["-p", resumePrompt, "--conversation", conversationID, "--output-format", "json"]
    }

    static func environment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        let home = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? FileManager.default.homeDirectoryForCurrentUser.path
        env["HOME"] = home
        let requiredPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let existing = (env["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        var merged: [String] = []
        for entry in existing + requiredPaths where !merged.contains(entry) {
            merged.append(entry)
        }
        env["PATH"] = merged.joined(separator: ":")
        return env
    }
}

@MainActor
final class AntigravityCLIResumeController: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var message = ""

    enum Outcome: Equatable {
        case observed
        case uncertain
        case notSent
        case deferred
    }

    private enum PreReservationFailure: Error {
        case sourceChanged
    }

    private final class LaunchedProcess: @unchecked Sendable {
        let process: Process
        private let lock = NSLock()
        private var exitStatus: Int32?

        init(process: Process) {
            self.process = process
            process.terminationHandler = { [weak self] finished in
                guard let self else { return }
                self.lock.lock()
                self.exitStatus = finished.terminationStatus
                self.lock.unlock()
            }
        }

        var pid: Int32 { process.processIdentifier }

        var terminatedStatus: Int32? {
            lock.lock()
            defer { lock.unlock() }
            if let exitStatus { return exitStatus }
            if !process.isRunning { return process.terminationStatus }
            return nil
        }
    }

    private let observationDuration: TimeInterval
    private let pollInterval: TimeInterval

    init(observationDuration: TimeInterval = 60, pollInterval: TimeInterval = 0.5) {
        self.observationDuration = max(0.05, observationDuration)
        self.pollInterval = max(0.02, pollInterval)
    }

    func send(
        executable: URL,
        target: AntigravityCLIQueueTarget,
        workspaceURL: URL,
        home: URL = AntigravityCLILocalPaths.home,
        store: AntigravityCLIResumeAttemptStore = .standard,
        authorize: @escaping @MainActor () throws -> Void = {},
        onSubmitted: @escaping @MainActor () -> Void = {}
    ) async -> Outcome {
        guard !busy else { return .notSent }
        var attempted = false
        busy = true
        defer { busy = false }

        do {
            let brainRoot = home.appendingPathComponent("brain", isDirectory: true)
                .resolvingSymlinksInPath().path + "/"
            guard target.source.resolvingSymlinksInPath().path.hasPrefix(brainRoot) else {
                throw AntigravityCLIQueueError.invalidSource
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: workspaceURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                message = AntigravityResumeBlockReason.workspaceUnavailable.message
                return .notSent
            }
            try target.revalidate()

            // Re-check all policy gates right before reserving the durable single-shot lock.
            do {
                try authorize()
            } catch {
                message = L10n.string("发送前条件已变化，已保留等待会话，未启动恢复。")
                return .deferred
            }

            attempted = true
            message = L10n.string("正在保存恢复记录并启动 Antigravity CLI…")

            let launchResult: (launched: LaunchedProcess, handle: FileHandle) = try await Task.detached(priority: .userInitiated) {
                do {
                    try target.revalidate()
                } catch {
                    throw PreReservationFailure.sourceChanged
                }
                let attemptHandle = try store.reserve(target)
                do {
                    try target.revalidate()
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = AntigravityCLIResumeSender.arguments(conversationID: target.conversationID)
                    process.currentDirectoryURL = workspaceURL
                    process.environment = AntigravityCLIResumeSender.environment()
                    // Null stdio prevents pipe-buffer deadlocks for long-running resumed turns.
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = FileHandle.nullDevice
                    process.standardError = FileHandle.nullDevice
                    let wrapped = LaunchedProcess(process: process)
                    try process.run()
                    try store.record(attemptHandle, target: target, state: "submitted", pid: wrapped.pid)
                    return (wrapped, attemptHandle)
                } catch {
                    try? store.record(attemptHandle, target: target, state: "uncertain", pid: nil)
                    try? attemptHandle.close()
                    throw error
                }
            }.value

            onSubmitted()
            message = L10n.string("已启动 Antigravity CLI 恢复，正在观察原会话进度…")

            let launched = launchResult.launched
            let attemptHandle = launchResult.handle
            let observationDuration = self.observationDuration
            let pollInterval = self.pollInterval

            let observed = await Task.detached(priority: .utility) {
                defer { try? attemptHandle.close() }
                let outcome = Self.observeTranscript(
                    source: target.source,
                    initialOffset: target.size,
                    initialFileID: target.fileID,
                    failedStepIndex: target.failedStepIndex,
                    process: launched,
                    duration: observationDuration,
                    pollInterval: pollInterval
                )
                try? store.record(
                    attemptHandle,
                    target: target,
                    state: outcome ? "observed" : "uncertain",
                    pid: launched.pid
                )
                return outcome
            }.value

            // Never terminate the child process on observation timeout:
            // the resumed CLI turn owns its lifecycle until completion.
            if observed {
                message = L10n.string("已启动 Antigravity CLI，并观察到原会话新增用户输入与模型进展。")
                return .observed
            } else {
                message = L10n.string("已启动 Antigravity CLI，但未在观察窗口内确认继续运行。请查看原会话，不会自动重试。")
                return .uncertain
            }
        } catch PreReservationFailure.sourceChanged {
            message = L10n.string("发送前条件已变化，已保留等待会话，未启动恢复。")
            return .deferred
        } catch AntigravityCLIQueueError.duplicate {
            message = AntigravityResumeBlockReason.previousAttempt.message
            return .uncertain
        } catch AntigravityCLIQueueError.invalidSource {
            message = L10n.string("会话记录已变化或末尾不再是额度中断，未启动恢复。")
            return attempted ? .uncertain : .deferred
        } catch {
            message = L10n.string("无法确认恢复是否已启动。请查看原会话；已有尝试记录会阻止自动重试。")
            return attempted ? .uncertain : .notSent
        }
    }

    nonisolated private static func observeTranscript(
        source: URL,
        initialOffset: UInt64,
        initialFileID: UInt64,
        failedStepIndex: Int,
        process: LaunchedProcess,
        duration: TimeInterval,
        pollInterval: TimeInterval
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + duration
        var offset = initialOffset
        var seenUserStepIndex: Int?
        var pendingBuffer = Data()

        while true {
            let status = Self.pollTranscriptOnce(
                source: source,
                initialFileID: initialFileID,
                offset: &offset,
                pendingBuffer: &pendingBuffer,
                failedStepIndex: failedStepIndex,
                seenUserStepIndex: &seenUserStepIndex
            )
            switch status {
            case .observed:
                return true
            case .failed:
                return false
            case .waiting:
                break
            }

            if let exitStatus = process.terminatedStatus, exitStatus != 0 {
                // Re-check once more in case output flushed immediately prior to exit.
                let finalCheck = Self.pollTranscriptOnce(
                    source: source,
                    initialFileID: initialFileID,
                    offset: &offset,
                    pendingBuffer: &pendingBuffer,
                    failedStepIndex: failedStepIndex,
                    seenUserStepIndex: &seenUserStepIndex
                )
                return finalCheck == .observed
            }

            if ProcessInfo.processInfo.systemUptime >= deadline {
                return false
            }
            usleep(useconds_t(max(20_000, Int(pollInterval * 1_000_000))))
        }
    }

    private enum PollResult { case waiting, observed, failed }

    nonisolated private static func pollTranscriptOnce(
        source: URL,
        initialFileID: UInt64,
        offset: inout UInt64,
        pendingBuffer: inout Data,
        failedStepIndex: Int,
        seenUserStepIndex: inout Int?
    ) -> PollResult {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: source.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              inode == initialFileID else {
            return .failed
        }
        guard let handle = try? FileHandle(forReadingFrom: source) else {
            return .waiting
        }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return .waiting }
        if size < offset { return .failed }
        guard size > offset else { return .waiting }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let chunk = try? handle.read(upToCount: Int(min(size - offset, 1024 * 1024))),
              !chunk.isEmpty else {
            return .waiting
        }
        offset += UInt64(chunk.count)
        pendingBuffer.append(chunk)

        while let newlineIndex = pendingBuffer.firstIndex(of: 10) {
            let line = Data(pendingBuffer[pendingBuffer.startIndex..<newlineIndex])
            pendingBuffer.removeSubrange(pendingBuffer.startIndex...newlineIndex)
            guard !line.isEmpty,
                  let record = AntigravityCLISessionEventParser.parseObservationRecord(line),
                  record.stepIndex > failedStepIndex else {
                continue
            }
            if record.isError {
                return .failed
            }
            if record.type == "USER_INPUT" {
                if seenUserStepIndex == nil || record.stepIndex < seenUserStepIndex! {
                    seenUserStepIndex = record.stepIndex
                }
            } else if let userStep = seenUserStepIndex, record.stepIndex > userStep {
                return .observed
            }
        }
        return .waiting
    }
}
