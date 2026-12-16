import Foundation
import CryptoKit
import Darwin
import AgentMeterCore

struct AntigravityBridgeHeartbeat: Codable, Equatable, Sendable {
    let version: Int
    let pluginVersion: String
    let pid: Int32
    let startedAt: TimeInterval
    let updatedAt: TimeInterval
    let agentapiAvailable: Bool
    let agentapiPath: String?
    let lsAddressPresent: Bool
    let csrfTokenPresent: Bool
    let supportsAsUser: Bool
    let sendMessageHelp: String?
}

struct AntigravityBridgeStopDebug: Codable, Equatable, Sendable {
    let timestamp: TimeInterval
    let surface: String
    let terminationReason: String
    let quotaExhausted: Bool
    let hasError: Bool
    let modelName: String?
    let hasTranscript: Bool
}

enum AntigravityBridgeInstallStatus: Equatable, Sendable {
    case notInstalled
    case needsUpdate(installedVersion: String?)
    case waitingForEnable
    case connected(AntigravityBridgeHeartbeat)
    case degraded(String, AntigravityBridgeHeartbeat)
}

struct AntigravityAppBridgePaths: Sendable {
    let pluginRoot: URL
    let bridgeDirectory: URL
    let appDataDirectory: URL

    static let pluginDirName = "agentmeter-antigravity-bridge"
    static let sidecarName = "resume-bridge"
    static let pluginVersion = "1.0.0"

    static var standard: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return Self(
            pluginRoot: home
                .appendingPathComponent(".gemini/config/plugins", isDirectory: true)
                .appendingPathComponent(pluginDirName, isDirectory: true),
            bridgeDirectory: home
                .appendingPathComponent("Library/Application Support/AgentMeter/AntigravityBridge", isDirectory: true),
            appDataDirectory: home
                .appendingPathComponent(".gemini/antigravity", isDirectory: true)
        )
    }

    var pluginManifestURL: URL { pluginRoot.appendingPathComponent("plugin.json") }
    var hooksManifestURL: URL { pluginRoot.appendingPathComponent("hooks.json") }
    var stopHookScriptURL: URL { pluginRoot.appendingPathComponent("hooks/stop_hook.py") }
    var sidecarDirectoryURL: URL { pluginRoot.appendingPathComponent("sidecars/\(Self.sidecarName)", isDirectory: true) }
    var sidecarManifestURL: URL { sidecarDirectoryURL.appendingPathComponent("sidecar.json") }
    var sidecarScriptURL: URL { sidecarDirectoryURL.appendingPathComponent("bridge.py") }

    var inboxDirectory: URL { bridgeDirectory.appendingPathComponent("inbox", isDirectory: true) }
    var outboxDirectory: URL { bridgeDirectory.appendingPathComponent("outbox", isDirectory: true) }
    var receiptsDirectory: URL { bridgeDirectory.appendingPathComponent("receipts", isDirectory: true) }
    var processedDirectory: URL { bridgeDirectory.appendingPathComponent("processed", isDirectory: true) }
    var heartbeatURL: URL { bridgeDirectory.appendingPathComponent("heartbeat.json") }
    var stopDebugURL: URL { bridgeDirectory.appendingPathComponent("last-stop-debug.json") }
}

struct AntigravityAppBridgeInstaller: Sendable {
    static let heartbeatFreshnessWindow: TimeInterval = 90
    let paths: AntigravityAppBridgePaths

    init(paths: AntigravityAppBridgePaths = .standard) {
        self.paths = paths
    }

    func install() throws {
        let manager = FileManager.default
        let directories = [
            paths.pluginRoot,
            paths.pluginRoot.appendingPathComponent("hooks", isDirectory: true),
            paths.sidecarDirectoryURL,
            paths.bridgeDirectory,
            paths.inboxDirectory,
            paths.outboxDirectory,
            paths.receiptsDirectory,
            paths.processedDirectory
        ]
        for dir in directories {
            try manager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        try writeAtomic(Data(Self.pluginManifestJSON.utf8), to: paths.pluginManifestURL, permissions: 0o644)
        try writeAtomic(Data(Self.hooksManifestJSON.utf8), to: paths.hooksManifestURL, permissions: 0o644)
        try writeAtomic(Data(Self.stopHookPython.utf8), to: paths.stopHookScriptURL, permissions: 0o755)
        try writeAtomic(Data(Self.sidecarManifestJSON.utf8), to: paths.sidecarManifestURL, permissions: 0o644)
        try writeAtomic(Data(Self.bridgeSidecarPython.utf8), to: paths.sidecarScriptURL, permissions: 0o755)
    }

    func uninstall() throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: paths.pluginRoot.path) {
            try manager.removeItem(at: paths.pluginRoot)
        }
    }

    func status(now: Date = Date()) -> AntigravityBridgeInstallStatus {
        let manager = FileManager.default
        guard manager.fileExists(atPath: paths.pluginManifestURL.path) else {
            return .notInstalled
        }

        let installedVersion = readInstalledVersion()
        guard installedVersion == AntigravityAppBridgePaths.pluginVersion,
              manager.fileExists(atPath: paths.hooksManifestURL.path),
              manager.fileExists(atPath: paths.stopHookScriptURL.path),
              manager.fileExists(atPath: paths.sidecarManifestURL.path),
              manager.fileExists(atPath: paths.sidecarScriptURL.path) else {
            return .needsUpdate(installedVersion: installedVersion)
        }

        guard let heartbeat = readHeartbeat() else {
            return .waitingForEnable
        }

        let age = now.timeIntervalSince1970 - heartbeat.updatedAt
        guard age >= -5 && age <= Self.heartbeatFreshnessWindow else {
            return .degraded(L10n.string("伴生 Sidecar 心跳已超时"), heartbeat)
        }
        guard heartbeat.pluginVersion == AntigravityAppBridgePaths.pluginVersion else {
            return .needsUpdate(installedVersion: heartbeat.pluginVersion)
        }
        guard heartbeat.agentapiAvailable else {
            return .degraded(L10n.string("Sidecar 环境未找到 agentapi"), heartbeat)
        }
        return .connected(heartbeat)
    }

    func readHeartbeat() -> AntigravityBridgeHeartbeat? {
        guard let data = try? Data(contentsOf: paths.heartbeatURL), data.count <= 64 * 1024 else {
            return nil
        }
        return try? JSONDecoder().decode(AntigravityBridgeHeartbeat.self, from: data)
    }

    func readStopDebug() -> AntigravityBridgeStopDebug? {
        guard let data = try? Data(contentsOf: paths.stopDebugURL), data.count <= 64 * 1024 else {
            return nil
        }
        return try? JSONDecoder().decode(AntigravityBridgeStopDebug.self, from: data)
    }

    private func readInstalledVersion() -> String? {
        guard let data = try? Data(contentsOf: paths.pluginManifestURL),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = object["version"] as? String else {
            return nil
        }
        return version
    }

    private func writeAtomic(_ data: Data, to url: URL, permissions: Int) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: temp.path,
            contents: nil,
            attributes: [.posixPermissions: permissions]
        ) else {
            throw NSError(domain: "AntigravityAppBridgeInstaller", code: 1)
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        let handle = try FileHandle(forWritingTo: temp)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        chmod(temp.path, mode_t(permissions))
        guard rename(temp.path, url.path) == 0 else {
            throw NSError(domain: "AntigravityAppBridgeInstaller", code: Int(errno))
        }
    }

    static let pluginManifestJSON: String = """
    {
      "name": "agentmeter-antigravity-bridge",
      "displayName": "AgentMeter Bridge",
      "version": "1.0.0",
      "description": "Connects AgentMeter Mac App with Antigravity Desktop to detect quota stops via Stop hook and resume idle sessions via sidecar agentapi.",
      "disabled": true
    }
    """ + "\n"

    static let hooksManifestJSON: String = """
    {
      "agentmeter-quota-stop": {
        "Stop": [
          {
            "type": "command",
            "command": "python3 ./hooks/stop_hook.py",
            "timeout": 5
          }
        ]
      }
    }
    """ + "\n"

    static let sidecarManifestJSON: String = """
    {
      "display_name": "AgentMeter Resume Bridge",
      "description": "Relays verified resume requests from AgentMeter Mac App to idle Antigravity App sessions via agentapi.",
      "command": "python3",
      "args": ["bridge.py"],
      "restart_policy": "always"
    }
    """ + "\n"

    static let stopHookPython: String = #"""
    #!/usr/bin/env python3
    import hashlib
    import json
    import os
    import re
    import stat
    import sys
    import time
    import uuid

    TRANSIENT_REJECTIONS = (
        "code 503",
        "unavailable",
        "no capacity available",
        "unauthenticated",
        "code 401",
        "code 403",
        "certificate has expired",
    )
    DIRECT_QUOTA_MARKERS = (
        "resource_exhausted",
        "resource has been exhausted",
        "usage limit",
        "5-hour limit",
        "weekly limit",
        "rate limit exceeded",
    )
    QUOTA_QUALIFIERS = (
        "exceeded",
        "exhausted",
        "reached",
        "limit",
        "depleted",
        "reset",
    )
    HTTP_429_MARKERS = (
        "code 429",
        "http 429",
        "status 429",
        "(429)",
    )
    MODEL_RE = re.compile(r"model\s+([a-zA-Z0-9._-]+)", re.IGNORECASE)
    TAIL_BYTES = 4096


    def bridge_dir() -> str:
        override = os.environ.get("AGENTMETER_BRIDGE_DIR", "").strip()
        if override:
            return override
        return os.path.expanduser("~/Library/Application Support/AgentMeter/AntigravityBridge")


    def atomic_write_json(path: str, payload: dict) -> None:
        directory = os.path.dirname(path)
        os.makedirs(directory, mode=0o700, exist_ok=True)
        tmp_path = os.path.join(directory, f".{uuid.uuid4().hex}.tmp")
        data = (json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(tmp_path, path)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise


    def is_quota_exhausted(message: str) -> bool:
        if not message:
            return False
        lowered = message.lower()
        if any(marker in lowered for marker in TRANSIENT_REJECTIONS):
            return False
        if any(marker in lowered for marker in DIRECT_QUOTA_MARKERS):
            return True
        if "quota" in lowered and any(q in lowered for q in QUOTA_QUALIFIERS):
            return True
        return any(marker in lowered for marker in HTTP_429_MARKERS)


    def detect_surface(transcript_path: str) -> str:
        if "/antigravity-cli/" in transcript_path:
            return "cli"
        if "/antigravity-ide/" in transcript_path:
            return "ide"
        if "/antigravity/" in transcript_path:
            return "app"
        return "unknown"


    def is_valid_uuid(value: str) -> bool:
        try:
            uuid.UUID(value)
            return True
        except (ValueError, TypeError, AttributeError):
            return False


    def inspect_transcript(path: str):
        if not path or not os.path.isabs(path):
            return None, None, None, None
        try:
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode):
                return None, None, None, None
            size = int(st.st_size)
            inode = int(st.st_ino)
            fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            try:
                with os.fdopen(fd, "rb") as handle:
                    start = max(0, size - TAIL_BYTES)
                    handle.seek(start)
                    tail = handle.read(TAIL_BYTES)
            except Exception:
                raise
            digest = hashlib.sha256(tail).hexdigest()
            inferred_model = None
            for line in reversed(tail.splitlines()):
                line = line.strip()
                if not line:
                    continue
                try:
                    obj = json.loads(line.decode("utf-8", errors="ignore"))
                except Exception:
                    continue
                model = obj.get("model")
                if isinstance(model, str) and model.strip() and model.strip().lower() != "auto":
                    inferred_model = model.strip()[:128]
                    break
            return size, inode, digest, inferred_model
        except OSError:
            return None, None, None, None


    def extract_model_from_error(message: str):
        match = MODEL_RE.search(message or "")
        if not match:
            return None
        candidate = match.group(1).strip(".,:;\"'()[]")
        if candidate and len(candidate.encode("utf-8")) <= 128:
            return candidate
        return None


    def main() -> None:
        try:
            raw = sys.stdin.read()
            payload = json.loads(raw) if raw.strip() else {}
            if not isinstance(payload, dict):
                payload = {}

            conversation_id = str(payload.get("conversationId") or "").strip()
            transcript_path = str(payload.get("transcriptPath") or "").strip()
            termination_reason = str(payload.get("terminationReason") or "").strip()
            error_text = str(payload.get("error") or "")
            raw_model = str(payload.get("modelName") or "").strip()
            workspace_paths = payload.get("workspacePaths")
            if not isinstance(workspace_paths, list):
                workspace_paths = []
            workspace_paths = [str(p) for p in workspace_paths if isinstance(p, str) and p][:8]
            cwd = str(payload.get("cwd") or "").strip()

            surface = detect_surface(transcript_path)
            quota_exhausted = is_quota_exhausted(error_text)
            now = time.time()

            debug_payload = {
                "timestamp": now,
                "surface": surface,
                "terminationReason": termination_reason,
                "quotaExhausted": quota_exhausted,
                "hasError": bool(error_text),
                "modelName": raw_model if raw_model and raw_model.lower() != "auto" else None,
                "hasTranscript": bool(transcript_path),
            }
            root = bridge_dir()
            atomic_write_json(os.path.join(root, "last-stop-debug.json"), debug_payload)

            if (
                surface == "app"
                and termination_reason == "ERROR"
                and quota_exhausted
                and is_valid_uuid(conversation_id)
            ):
                t_size, t_inode, t_digest, t_model = inspect_transcript(transcript_path)
                model_name = raw_model if raw_model and raw_model.lower() != "auto" else (t_model or extract_model_from_error(error_text))
                event_id = str(uuid.uuid4())
                event = {
                    "version": 1,
                    "eventID": event_id,
                    "surface": "app",
                    "conversationID": conversation_id,
                    "modelName": model_name,
                    "workspacePaths": workspace_paths,
                    "cwd": cwd if cwd else None,
                    "transcriptPath": transcript_path if t_size is not None else None,
                    "transcriptSize": t_size,
                    "transcriptFileID": t_inode,
                    "transcriptTailSHA256": t_digest,
                    "terminationReason": termination_reason,
                    "quotaExhausted": True,
                    "stoppedAt": now,
                }
                atomic_write_json(os.path.join(root, "inbox", f"{event_id}.json"), event)
        except Exception:
            pass
        finally:
            sys.stdout.write("{}\n")
            sys.stdout.flush()


    if __name__ == "__main__":
        main()
    """#

    static let bridgeSidecarPython: String = #"""
    #!/usr/bin/env python3
    import hashlib
    import json
    import os
    import re
    import shutil
    import signal
    import stat
    import subprocess
    import sys
    import time
    import urllib.error
    import urllib.request
    import uuid

    PLUGIN_VERSION = "1.0.0"
    TAIL_BYTES = 4096
    HEARTBEAT_INTERVAL = 15.0
    POLL_INTERVAL = 1.0
    UUID_RE = re.compile(r"^[0-9a-fA-F-]{36}$")
    RUNNING = True


    def handle_signal(_signum, _frame):
        global RUNNING
        RUNNING = False


    def bridge_dir() -> str:
        override = os.environ.get("AGENTMETER_BRIDGE_DIR", "").strip()
        if override:
            return override
        return os.path.expanduser("~/Library/Application Support/AgentMeter/AntigravityBridge")


    def atomic_write_json(path: str, payload: dict) -> None:
        directory = os.path.dirname(path)
        os.makedirs(directory, mode=0o700, exist_ok=True)
        tmp_path = os.path.join(directory, f".{uuid.uuid4().hex}.tmp")
        data = (json.dumps(payload, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")
        fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(tmp_path, path)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise


    def sanitize_detail(text: str) -> str:
        csrf = os.environ.get("ANTIGRAVITY_CSRF_TOKEN", "")
        cleaned = (text or "").replace("\r", " ").replace("\n", " ").strip()
        if csrf:
            cleaned = cleaned.replace(csrf, "[redacted]")
        return cleaned[:512]


    def probe_agentapi():
        path = shutil.which("agentapi")
        if not path:
            return False, None, False, None
        help_text = ""
        try:
            proc = subprocess.run(
                [path, "send-message", "--help"],
                capture_output=True,
                text=True,
                timeout=5,
            )
            help_text = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()[:1500]
        except Exception as exc:
            help_text = f"help_failed: {exc}"[:1500]
        supports_as_user = "--as-user" in help_text
        return True, path, supports_as_user, sanitize_detail(help_text) if help_text else None


    def write_heartbeat(root: str, started_at: float, info: tuple) -> None:
        available, path, supports_as_user, help_text = info
        payload = {
            "version": 1,
            "pluginVersion": PLUGIN_VERSION,
            "pid": os.getpid(),
            "startedAt": started_at,
            "updatedAt": time.time(),
            "agentapiAvailable": bool(available),
            "agentapiPath": path,
            "lsAddressPresent": bool(os.environ.get("ANTIGRAVITY_LS_ADDRESS", "").strip()),
            "csrfTokenPresent": bool(os.environ.get("ANTIGRAVITY_CSRF_TOKEN", "").strip()),
            "supportsAsUser": bool(supports_as_user),
            "sendMessageHelp": help_text,
        }
        atomic_write_json(os.path.join(root, "heartbeat.json"), payload)


    def check_conversation_state(conversation_id: str):
        addr = os.environ.get("ANTIGRAVITY_LS_ADDRESS", "").strip()
        token = os.environ.get("ANTIGRAVITY_CSRF_TOKEN", "").strip()
        if not addr or not token:
            return None
        url = f"http://{addr}/product.v1.ConversationService/GetConversation"
        body = json.dumps({"conversationId": conversation_id}).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=body,
            headers={
                "Content-Type": "application/json",
                "Connect-Protocol-Version": "1",
                "x-antigravity-csrf-token": token,
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=3) as resp:
                if resp.status != 200:
                    return None
                data = json.loads(resp.read().decode("utf-8", errors="ignore"))
        except (urllib.error.URLError, TimeoutError, OSError, ValueError):
            return None

        conversation = data.get("conversation") if isinstance(data, dict) else None
        if not isinstance(conversation, dict):
            return None
        annotations = conversation.get("annotations") if isinstance(conversation.get("annotations"), dict) else {}
        if annotations.get("archived") is True:
            return "sessionArchived"
        state = conversation.get("state") if isinstance(conversation.get("state"), dict) else {}
        run_state = state.get("runState")
        if isinstance(run_state, str) and run_state and run_state != "RUN_STATE_IDLE":
            return "sessionActive"
        return None


    def verify_transcript(req: dict) -> bool:
        path = req.get("expectedTranscriptPath")
        if not path:
            return True
        expected_size = req.get("expectedTranscriptSize")
        expected_inode = req.get("expectedTranscriptFileID")
        expected_digest = req.get("expectedTranscriptTailSHA256")
        if expected_size is None or expected_inode is None or not expected_digest:
            return False
        try:
            st = os.lstat(path)
            if not stat.S_ISREG(st.st_mode):
                return False
            if int(st.st_size) != int(expected_size) or int(st.st_ino) != int(expected_inode):
                return False
            fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
            with os.fdopen(fd, "rb") as handle:
                start = max(0, int(st.st_size) - TAIL_BYTES)
                handle.seek(start)
                tail = handle.read(TAIL_BYTES)
            return hashlib.sha256(tail).hexdigest() == str(expected_digest)
        except OSError:
            return False


    def write_receipt(root: str, attempt_id: str, conversation_id: str, status: str, reason=None, exit_code=None, detail=None) -> None:
        receipt = {
            "version": 1,
            "attemptID": attempt_id,
            "conversationID": conversation_id,
            "status": status,
            "reason": reason,
            "exitCode": exit_code,
            "detail": sanitize_detail(detail) if detail else None,
            "completedAt": time.time(),
        }
        atomic_write_json(os.path.join(root, "receipts", f"{attempt_id}.json"), receipt)


    def reserve_attempt(root: str, attempt_id: str) -> bool:
        processed = os.path.join(root, "processed")
        os.makedirs(processed, mode=0o700, exist_ok=True)
        lock_path = os.path.join(processed, f"{attempt_id}.lock")
        try:
            fd = os.open(lock_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
            with os.fdopen(fd, "wb") as handle:
                handle.write(f"{time.time()}\n".encode("utf-8"))
                handle.flush()
                os.fsync(handle.fileno())
            return True
        except FileExistsError:
            return False


    def invoke_agentapi(agentapi_path: str, supports_as_user: bool, conversation_id: str, prompt: str):
        commands = []
        if supports_as_user:
            commands.append([agentapi_path, "send-message", "--as-user", conversation_id, prompt])
        commands.append([agentapi_path, "send-message", conversation_id, prompt])

        last_code = None
        last_detail = ""
        for idx, cmd in enumerate(commands):
            try:
                proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
            except Exception as exc:
                return 1, f"exec_failed: {exc}"
            last_code = proc.returncode
            combined = ((proc.stdout or "") + " " + (proc.stderr or "")).strip()
            last_detail = combined
            if proc.returncode == 0:
                return 0, combined
            lowered = combined.lower()
            is_flag_error = any(token in lowered for token in ("unknown flag", "invalid flag", "flag provided but not defined", "unrecognized option"))
            if idx == 0 and supports_as_user and is_flag_error:
                continue
            break
        return last_code, last_detail


    def process_outbox_file(root: str, path: str, info: tuple) -> None:
        try:
            with open(path, "rb") as handle:
                req = json.loads(handle.read().decode("utf-8"))
        except Exception:
            try:
                os.unlink(path)
            except OSError:
                pass
            return

        attempt_id = str(req.get("attemptID") or "").strip()
        conversation_id = str(req.get("conversationID") or "").strip()
        prompt = str(req.get("prompt") or "继续")
        expires_at = req.get("expiresAt")
        skip_transcript = bool(req.get("skipTranscriptCheck", False))

        if not attempt_id or not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", attempt_id) or not UUID_RE.match(conversation_id):
            try:
                os.unlink(path)
            except OSError:
                pass
            return

        if not reserve_attempt(root, attempt_id):
            try:
                os.unlink(path)
            except OSError:
                pass
            write_receipt(root, attempt_id, conversation_id, "blocked", reason="previousAttempt", detail="duplicate attemptID")
            return

        try:
            os.unlink(path)
        except OSError:
            pass

        now = time.time()
        if isinstance(expires_at, (int, float)) and now > float(expires_at):
            write_receipt(root, attempt_id, conversation_id, "expired", reason="expired", detail="request expired")
            return

        available, agentapi_path, supports_as_user, _ = info
        if not available or not agentapi_path:
            write_receipt(root, attempt_id, conversation_id, "failed", reason="bridgeDegraded", detail="agentapi missing")
            return

        blocked_reason = check_conversation_state(conversation_id)
        if blocked_reason:
            write_receipt(root, attempt_id, conversation_id, "blocked", reason=blocked_reason, detail=blocked_reason)
            return

        if not skip_transcript and not verify_transcript(req):
            write_receipt(root, attempt_id, conversation_id, "blocked", reason="sessionChanged", detail="transcript fingerprint mismatch")
            return

        code, detail = invoke_agentapi(agentapi_path, supports_as_user, conversation_id, prompt)
        if code == 0:
            write_receipt(root, attempt_id, conversation_id, "submitted", exit_code=0, detail=detail)
        else:
            write_receipt(root, attempt_id, conversation_id, "failed", reason="sendFailed", exit_code=code, detail=detail)


    def process_outbox(root: str, info: tuple) -> None:
        outbox = os.path.join(root, "outbox")
        if not os.path.isdir(outbox):
            return
        for name in sorted(os.listdir(outbox)):
            if not name.endswith(".json") or name.startswith("."):
                continue
            full_path = os.path.join(outbox, name)
            try:
                st = os.lstat(full_path)
                if not stat.S_ISREG(st.st_mode):
                    continue
            except OSError:
                continue
            process_outbox_file(root, full_path, info)


    def main() -> None:
        signal.signal(signal.SIGTERM, handle_signal)
        signal.signal(signal.SIGINT, handle_signal)
        root = bridge_dir()
        for sub in ("inbox", "outbox", "receipts", "processed"):
            os.makedirs(os.path.join(root, sub), mode=0o700, exist_ok=True)
        started_at = time.time()
        info = probe_agentapi()
        write_heartbeat(root, started_at, info)
        last_heartbeat = time.time()

        once = os.environ.get("AGENTMETER_BRIDGE_ONCE", "") == "1"
        while RUNNING:
            process_outbox(root, info)
            if once:
                break
            now = time.time()
            if now - last_heartbeat >= HEARTBEAT_INTERVAL:
                write_heartbeat(root, started_at, info)
                last_heartbeat = now
            time.sleep(POLL_INTERVAL)


    if __name__ == "__main__":
        main()
    """#
}
