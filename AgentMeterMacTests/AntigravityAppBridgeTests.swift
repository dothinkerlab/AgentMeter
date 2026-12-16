import AgentMeterCore
import CryptoKit
import XCTest
@testable import AgentMeter

final class AntigravityAppBridgeTests: XCTestCase {
    private let conversationID = "44444444-4444-4444-4444-444444444444"
    private let geminiDescription = "Models within this group: Gemini 4 Neon, Gemini 4 Carbon"

    func testInstallerLifecycleAndManifestValidity() throws {
        let paths = try makeTempPaths()
        let installer = AntigravityAppBridgeInstaller(paths: paths)
        XCTAssertEqual(installer.status(), .notInstalled)

        try installer.install()
        XCTAssertEqual(installer.status(), .waitingForEnable)

        // Verify valid JSON manifests and expected plugin/hook/sidecar shapes.
        let plugin = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.pluginManifestURL)) as? [String: Any]
        XCTAssertEqual(plugin?["name"] as? String, AntigravityAppBridgePaths.pluginDirName)
        XCTAssertEqual(plugin?["version"] as? String, AntigravityAppBridgePaths.pluginVersion)
        XCTAssertEqual(plugin?["disabled"] as? Bool, true)
        XCTAssertEqual(Set(plugin?.keys.map { $0 } ?? []), ["name", "displayName", "version", "description", "disabled"])

        let hooks = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.hooksManifestURL)) as? [String: Any]
        let hookSpec = hooks?["agentmeter-quota-stop"] as? [String: Any]
        let stopHandlers = hookSpec?["Stop"] as? [[String: Any]]
        XCTAssertEqual(stopHandlers?.count, 1)
        XCTAssertEqual(stopHandlers?.first?["type"] as? String, "command")

        let sidecar = try JSONSerialization.jsonObject(with: Data(contentsOf: paths.sidecarManifestURL)) as? [String: Any]
        XCTAssertEqual(sidecar?["command"] as? String, "python3")
        XCTAssertEqual(sidecar?["args"] as? [String], ["bridge.py"])
        XCTAssertEqual(sidecar?["restart_policy"] as? String, "always")

        // Verify fresh heartbeat -> connected, stale -> degraded, version mismatch -> needsUpdate.
        let now = Date()
        let freshHeartbeat = AntigravityBridgeHeartbeat(
            version: 1,
            pluginVersion: AntigravityAppBridgePaths.pluginVersion,
            pid: 1234,
            startedAt: now.timeIntervalSince1970 - 10,
            updatedAt: now.timeIntervalSince1970,
            agentapiAvailable: true,
            agentapiPath: "/usr/local/bin/agentapi",
            lsAddressPresent: true,
            csrfTokenPresent: true,
            supportsAsUser: false,
            sendMessageHelp: "usage"
        )
        try JSONEncoder().encode(freshHeartbeat).write(to: paths.heartbeatURL)
        XCTAssertEqual(installer.status(now: now), .connected(freshHeartbeat))
        if case .degraded = installer.status(now: now.addingTimeInterval(120)) {
            // Expected.
        } else {
            XCTFail("Expected degraded status for stale heartbeat")
        }

        let oldPlugin = #"{"name":"agentmeter-antigravity-bridge","version":"0.9.0"}"#
        try Data(oldPlugin.utf8).write(to: paths.pluginManifestURL)
        XCTAssertEqual(installer.status(now: now), .needsUpdate(installedVersion: "0.9.0"))

        try installer.uninstall()
        XCTAssertEqual(installer.status(now: now), .notInstalled)
    }

    func testStopHookScriptFilters503WritesMetadataOnlyEventAndNeverBlocks() throws {
        let paths = try makeTempPaths()
        let installer = AntigravityAppBridgeInstaller(paths: paths)
        try installer.install()

        let transcript = paths.appDataDirectory
            .appendingPathComponent("brain/\(conversationID)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"step_index\":1,\"model\":\"gemini-4-neon-high\",\"type\":\"PLANNER_RESPONSE\"}\n".utf8).write(to: transcript)

        // Transient 503 must emit {} and NOT enqueue an inbox event.
        let transientInput = """
        {"conversationId":"\(conversationID)","transcriptPath":"\(transcript.path)","terminationReason":"ERROR","error":"UNAVAILABLE (code 503): No capacity available","modelName":"auto","lastUserInput":"secret prompt text"}
        """
        let transientOut = try runPython(script: paths.stopHookScriptURL, env: ["AGENTMETER_BRIDGE_DIR": paths.bridgeDirectory.path], stdin: transientInput)
        XCTAssertEqual(transientOut.trimmingCharacters(in: .whitespacesAndNewlines), "{}")
        let inboxAfter503 = try FileManager.default.contentsOfDirectory(atPath: paths.inboxDirectory.path)
        XCTAssertTrue(inboxAfter503.isEmpty)

        // Genuine 429 quota error must enqueue a metadata-only inbox event without lastUserInput.
        let quotaInput = """
        {"conversationId":"\(conversationID)","transcriptPath":"\(transcript.path)","workspacePaths":["/tmp/demo"],"cwd":"/tmp/demo","terminationReason":"ERROR","error":"RESOURCE_EXHAUSTED (code 429): 5-hour quota exceeded","modelName":"auto","lastUserInput":"TOP_SECRET_USER_TEXT"}
        """
        let quotaOut = try runPython(script: paths.stopHookScriptURL, env: ["AGENTMETER_BRIDGE_DIR": paths.bridgeDirectory.path], stdin: quotaInput)
        XCTAssertEqual(quotaOut.trimmingCharacters(in: .whitespacesAndNewlines), "{}")

        let inboxFiles = try FileManager.default.contentsOfDirectory(at: paths.inboxDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(inboxFiles.count, 1)
        let inboxFile = try XCTUnwrap(inboxFiles.first)
        let rawEvent = try Data(contentsOf: inboxFile)
        XCTAssertFalse(String(decoding: rawEvent, as: UTF8.self).contains("TOP_SECRET_USER_TEXT"))

        let event = try JSONDecoder().decode(AntigravityAppInboxEvent.self, from: rawEvent)
        XCTAssertEqual(event.surface, "app")
        XCTAssertEqual(event.conversationID, conversationID)
        XCTAssertEqual(event.modelName, "gemini-4-neon-high")
        XCTAssertTrue(event.quotaExhausted)
        XCTAssertNotNil(event.transcriptTailSHA256)
        XCTAssertNotNil(installer.readStopDebug())
    }

    func testBridgeSidecarScriptRedactsCSRFProcessesOnceRejectsExpiredAndTampered() throws {
        let paths = try makeTempPaths()
        let installer = AntigravityAppBridgeInstaller(paths: paths)
        try installer.install()

        let transcript = paths.appDataDirectory
            .appendingPathComponent("brain/\(conversationID)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"step_index\":1,\"type\":\"ERROR_MESSAGE\"}\n".utf8).write(to: transcript)
        let fingerprint = try XCTUnwrap(AntigravityAppTranscriptFingerprint.compute(at: transcript.path, allowedRoot: paths.appDataDirectory))

        // Fake agentapi script logs invocations.
        let fakeBin = paths.bridgeDirectory.deletingLastPathComponent().appendingPathComponent("fake-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let callLog = paths.bridgeDirectory.deletingLastPathComponent().appendingPathComponent("agentapi-calls.log")
        let fakeAgentAPI = fakeBin.appendingPathComponent("agentapi")
        let script = """
        #!/bin/sh
        if [ "$2" = "--help" ]; then
          echo "usage: agentapi send-message <id> <prompt>"
          exit 0
        fi
        echo "$@" >> "\(callLog.path)"
        echo "queued ok"
        exit 0
        """
        try Data(script.utf8).write(to: fakeAgentAPI)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgentAPI.path)

        let secretCSRF = "SUPER_SECRET_CSRF_TOKEN_XYZ"
        let env = [
            "AGENTMETER_BRIDGE_DIR": paths.bridgeDirectory.path,
            "AGENTMETER_BRIDGE_ONCE": "1",
            "ANTIGRAVITY_CSRF_TOKEN": secretCSRF,
            "PATH": "\(fakeBin.path):/usr/bin:/bin"
        ]

        // 1. Valid request.
        let now = Date().timeIntervalSince1970
        let validReq = AntigravityAppOutboxRequest(
            version: 1,
            attemptID: "attempt-valid",
            conversationID: conversationID,
            prompt: "继续",
            expectedTranscriptPath: fingerprint.path,
            expectedTranscriptSize: fingerprint.size,
            expectedTranscriptFileID: fingerprint.fileID,
            expectedTranscriptTailSHA256: fingerprint.tailSHA256,
            createdAt: now,
            expiresAt: now + 60,
            skipTranscriptCheck: false
        )
        try JSONEncoder().encode(validReq).write(to: paths.outboxDirectory.appendingPathComponent("attempt-valid.json"))

        // 2. Expired request.
        let expiredReq = AntigravityAppOutboxRequest(
            version: 1,
            attemptID: "attempt-expired",
            conversationID: conversationID,
            prompt: "继续",
            expectedTranscriptPath: fingerprint.path,
            expectedTranscriptSize: fingerprint.size,
            expectedTranscriptFileID: fingerprint.fileID,
            expectedTranscriptTailSHA256: fingerprint.tailSHA256,
            createdAt: now - 120,
            expiresAt: now - 60,
            skipTranscriptCheck: false
        )
        try JSONEncoder().encode(expiredReq).write(to: paths.outboxDirectory.appendingPathComponent("attempt-expired.json"))

        // 3. Tampered size request.
        let tamperedReq = AntigravityAppOutboxRequest(
            version: 1,
            attemptID: "attempt-tampered",
            conversationID: conversationID,
            prompt: "继续",
            expectedTranscriptPath: fingerprint.path,
            expectedTranscriptSize: fingerprint.size + 100,
            expectedTranscriptFileID: fingerprint.fileID,
            expectedTranscriptTailSHA256: fingerprint.tailSHA256,
            createdAt: now,
            expiresAt: now + 60,
            skipTranscriptCheck: false
        )
        try JSONEncoder().encode(tamperedReq).write(to: paths.outboxDirectory.appendingPathComponent("attempt-tampered.json"))

        _ = try runPython(script: paths.sidecarScriptURL, env: env, stdin: "")

        let rawHeartbeat = try Data(contentsOf: paths.heartbeatURL)
        XCTAssertFalse(String(decoding: rawHeartbeat, as: UTF8.self).contains(secretCSRF))
        let heartbeat = try JSONDecoder().decode(AntigravityBridgeHeartbeat.self, from: rawHeartbeat)
        XCTAssertTrue(heartbeat.csrfTokenPresent)
        XCTAssertFalse(heartbeat.lsAddressPresent)
        XCTAssertTrue(heartbeat.agentapiAvailable)
        XCTAssertFalse(heartbeat.supportsAsUser)

        let validReceipt = try JSONDecoder().decode(
            AntigravityAppBridgeReceipt.self,
            from: Data(contentsOf: paths.receiptsDirectory.appendingPathComponent("attempt-valid.json"))
        )
        XCTAssertEqual(validReceipt.status, "submitted")

        let expiredReceipt = try JSONDecoder().decode(
            AntigravityAppBridgeReceipt.self,
            from: Data(contentsOf: paths.receiptsDirectory.appendingPathComponent("attempt-expired.json"))
        )
        XCTAssertEqual(expiredReceipt.status, "expired")

        let tamperedReceipt = try JSONDecoder().decode(
            AntigravityAppBridgeReceipt.self,
            from: Data(contentsOf: paths.receiptsDirectory.appendingPathComponent("attempt-tampered.json"))
        )
        XCTAssertEqual(tamperedReceipt.status, "blocked")
        XCTAssertEqual(tamperedReceipt.reason, "sessionChanged")

        // Re-submitting valid attemptID must be rejected as duplicate without calling agentapi again.
        try JSONEncoder().encode(validReq).write(to: paths.outboxDirectory.appendingPathComponent("attempt-valid.json"))
        _ = try runPython(script: paths.sidecarScriptURL, env: env, stdin: "")
        let dupReceipt = try JSONDecoder().decode(
            AntigravityAppBridgeReceipt.self,
            from: Data(contentsOf: paths.receiptsDirectory.appendingPathComponent("attempt-valid.json"))
        )
        XCTAssertEqual(dupReceipt.status, "blocked")
        XCTAssertEqual(dupReceipt.reason, "previousAttempt")

        let calls = try String(contentsOf: callLog, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls[0].contains(conversationID))
    }

    @MainActor
    func testCoordinatorWaitsOnQuotaDispatchesToOutboxAndObservesTranscript() async throws {
        let paths = try makeTempPaths()
        let installer = AntigravityAppBridgeInstaller(paths: paths)
        try installer.install()

        var currentNow = Date()
        let transcript = paths.appDataDirectory
            .appendingPathComponent("brain/\(conversationID)/.system_generated/logs/transcript.jsonl")
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"step_index\":1,\"type\":\"ERROR_MESSAGE\"}\n".utf8).write(to: transcript)
        let fingerprint = try XCTUnwrap(AntigravityAppTranscriptFingerprint.compute(at: transcript.path, allowedRoot: paths.appDataDirectory))

        let quotaBox = AppQuotaBox(
            makeQuota(gemini5h: 0.0, gemini5hReset: currentNow.addingTimeInterval(3600), geminiWeekly: 0.8, geminiWeeklyReset: currentNow.addingTimeInterval(86_400), now: currentNow)
        )
        let suite = "AntigravityAppBridgeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let root = paths.bridgeDirectory.deletingLastPathComponent()
        let coordinator = AntigravityAppResumeCoordinator(
            defaults: defaults,
            paths: paths,
            storeURL: root.appendingPathComponent("state/checkpoint.json"),
            attemptsDirectory: root.appendingPathComponent("state/attempts", isDirectory: true),
            now: { currentNow },
            fetchQuota: { quotaBox.value },
            receiptTimeout: 3,
            observationDuration: 3,
            pollInterval: 0.05
        )
        coordinator.setEnabled(true, now: currentNow)
        await Task.yield()

        // Write fresh inbox event.
        currentNow = currentNow.addingTimeInterval(5)
        let event = AntigravityAppInboxEvent(
            version: 1,
            eventID: UUID().uuidString,
            surface: "app",
            conversationID: conversationID,
            modelName: "gemini-4-neon-high",
            workspacePaths: ["/tmp/demo"],
            cwd: "/tmp/demo",
            transcriptPath: fingerprint.path,
            transcriptSize: fingerprint.size,
            transcriptFileID: fingerprint.fileID,
            transcriptTailSHA256: fingerprint.tailSHA256,
            terminationReason: "ERROR",
            quotaExhausted: true,
            stoppedAt: currentNow.timeIntervalSince1970
        )
        try JSONEncoder().encode(event).write(to: paths.inboxDirectory.appendingPathComponent("\(event.eventID).json"))

        // Without heartbeat -> blocked(.bridgeUnavailable).
        await coordinator.poll(now: currentNow)
        let candidate = try XCTUnwrap(coordinator.pending.first)
        XCTAssertEqual(coordinator.checks[candidate.id], .blocked(.bridgeUnavailable))

        // Write fresh heartbeat, quota still 0% -> waiting.
        currentNow = currentNow.addingTimeInterval(1)
        let heartbeat = AntigravityBridgeHeartbeat(
            version: 1,
            pluginVersion: AntigravityAppBridgePaths.pluginVersion,
            pid: 99,
            startedAt: currentNow.timeIntervalSince1970,
            updatedAt: currentNow.timeIntervalSince1970,
            agentapiAvailable: true,
            agentapiPath: "/usr/local/bin/agentapi",
            lsAddressPresent: true,
            csrfTokenPresent: true,
            supportsAsUser: false,
            sendMessageHelp: nil
        )
        try JSONEncoder().encode(heartbeat).write(to: paths.heartbeatURL)
        quotaBox.set(makeQuota(gemini5h: 0.0, gemini5hReset: currentNow.addingTimeInterval(3600), geminiWeekly: 0.8, geminiWeeklyReset: currentNow.addingTimeInterval(86_400), now: currentNow))
        await coordinator.recheck()
        if case .waiting = coordinator.checks[candidate.id] {
            // Expected.
        } else {
            XCTFail("Expected waiting when 5H quota is 0%, got \(String(describing: coordinator.checks[candidate.id]))")
        }

        // Start a fake responder task that watches outbox, writes submitted receipt, and appends progress to transcript.
        let responder = Task.detached {
            let outbox = paths.outboxDirectory
            let receipts = paths.receiptsDirectory
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if let files = try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil),
                   let file = files.first(where: { $0.pathExtension == "json" }),
                   let data = try? Data(contentsOf: file),
                   let req = try? JSONDecoder().decode(AntigravityAppOutboxRequest.self, from: data) {
                    let receipt = AntigravityAppBridgeReceipt(
                        version: 1,
                        attemptID: req.attemptID,
                        conversationID: req.conversationID,
                        status: "submitted",
                        reason: nil,
                        exitCode: 0,
                        detail: "ok",
                        completedAt: Date().timeIntervalSince1970
                    )
                    try? JSONEncoder().encode(receipt).write(to: receipts.appendingPathComponent("\(req.attemptID).json"))
                    if let handle = try? FileHandle(forWritingTo: transcript) {
                        _ = try? handle.seekToEnd()
                        try? handle.write(contentsOf: Data("{\"step_index\":2,\"type\":\"USER_INPUT\"}\n".utf8))
                        try? handle.close()
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        // Recover both buckets -> dispatch and observe!
        currentNow = currentNow.addingTimeInterval(2)
        quotaBox.set(makeQuota(gemini5h: 0.9, gemini5hReset: currentNow.addingTimeInterval(3600), geminiWeekly: 0.8, geminiWeeklyReset: currentNow.addingTimeInterval(86_400), now: currentNow))
        await coordinator.recheck()
        await responder.value

        XCTAssertTrue(coordinator.pending.isEmpty)
        XCTAssertEqual(coordinator.candidates.first?.state, .observed)
    }

    private func makeTempPaths() throws -> AntigravityAppBridgePaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-bridge-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return AntigravityAppBridgePaths(
            pluginRoot: root.appendingPathComponent("plugins/agentmeter-antigravity-bridge", isDirectory: true),
            bridgeDirectory: root.appendingPathComponent("bridge", isDirectory: true),
            appDataDirectory: root.appendingPathComponent("antigravity", isDirectory: true)
        )
    }

    private func runPython(script: URL, env: [String: String], stdin: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path]
        process.environment = env
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        if !stdin.isEmpty {
            inputPipe.fileHandleForWriting.write(Data(stdin.utf8))
        }
        try inputPipe.fileHandleForWriting.close()
        let stdout = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "python3 stderr: \(String(decoding: stderr, as: UTF8.self))")
        return String(decoding: stdout, as: UTF8.self)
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
                )
            ],
            updatedAt: now
        )
    }
}

private final class AppQuotaBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: MacAntigravityQuota
    init(_ value: MacAntigravityQuota) { self.storage = value }
    var value: MacAntigravityQuota { lock.lock(); defer { lock.unlock() }; return storage }
    func set(_ value: MacAntigravityQuota) { lock.lock(); defer { lock.unlock() }; storage = value }
}
