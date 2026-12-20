#if os(macOS)
import Darwin
import Foundation
import Security

/// Run the official CLI's local /usage command. Never read the caller's Claude
/// credentials, persist the report, or fall back to OAuth on errors.
public enum ClaudeCLIUsage {
    public static let source = "claude_cli_usage"

    public enum Failure: Error, Sendable, Equatable {
        case notInstalled, untrustedBinary, launch, timeout, outputLimit
        case notSignedIn, unavailable, invalidReport
    }

    public static func fetch() async throws -> QuotaSnapshot {
        try Task.checkCancellation()
        let executable = try resolve()
        let user = NSUserName()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.environment = [
            "HOME": home.path, "USER": user, "LOGNAME": user, "LANG": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/zsh",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
            "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1",
            "DISABLE_ERROR_REPORTING": "1", "CLAUDE_CODE_SKIP_PROMPT_HISTORY": "1",
            "CLAUDE_CODE_DISABLE_BACKGROUND_TASKS": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        ]
        process.arguments = [
            "--safe-mode", "--strict-mcp-config", "--no-session-persistence",
            "--settings", #"{"disableAllHooks":true,"remoteControlAtStartup":false,"disableDeepLinkRegistration":"disable"}"#,
            "--tools", "", "--max-turns", "0", "--output-format", "json", "--print", "/usage",
        ]
        let report = try await run(process)
        return try parse(report)
    }

    // A menu bar app must not launch an arbitrary script from the user's PATH.
    private static func resolve() throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let paths = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                     home.appendingPathComponent(".local/bin/claude").path]
        var requirement: SecRequirement?
        let rule = #"anchor apple generic and identifier "com.anthropic.claude-code" and certificate leaf[subject.OU] = "Q6L2SF6YDW""#
        let flags = SecCSFlags(rawValue: 0)
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess,
              let requirement else { throw Failure.untrustedBinary }
        var found = false
        for path in paths where FileManager.default.isExecutableFile(atPath: path) {
            found = true
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            var code: SecStaticCode?
            if SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess,
               let code, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess {
                return url
            }
        }
        throw found ? Failure.untrustedBinary : Failure.notInstalled
    }

    // Drain stdout while the process runs. Don't let a full pipe, inherited
    // descriptor, or a stuck child block Codex and Cursor collection.
    static func run(_ process: Process, timeout: Duration = .seconds(15)) async throws -> Data {
        let pipe = Pipe()
        let input = pipe.fileHandleForReading
        let fd = input.fileDescriptor
        defer { try? input.close() }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.launch }
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try Task.checkCancellation()
        do { try process.run() } catch { throw Failure.launch }
        defer {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        let deadline = ContinuousClock.now + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard data.count + count <= 256 * 1024 else { throw Failure.outputLimit }
                data.append(contentsOf: buffer.prefix(count))
                continue
            }
            if count == 0 && !process.isRunning { break }
            if count < 0 && errno != EAGAIN && errno != EINTR { throw Failure.unavailable }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw Failure.unavailable
        }
        return data
    }

    private struct Report: Decodable {
        let local_command: String
        let subtype: String
        let is_error: Bool
        let num_turns: Int
        let total_cost_usd: Double
        let result: String
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> QuotaSnapshot {
        guard let report = try? JSONDecoder().decode(Report.self, from: data),
              report.local_command == "usage", report.subtype == "success", !report.is_error,
              report.num_turns == 0, report.total_cost_usd == 0 else { throw Failure.invalidReport }

        var windows: [QuotaWindow] = []
        var seen = Set<String>()
        for raw in report.result.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("What's contributing") || line.hasPrefix("Approximate ·") { break }
            if line.contains("Not logged in") || line.contains("Please run /login") { throw Failure.notSignedIn }
            if line.hasPrefix("Failed to load usage") { throw Failure.unavailable }
            guard line.hasPrefix("Current session:") || line.hasPrefix("Current week") else { continue }
            guard let m = line.wholeMatch(of: #/Current (session|week)(?: \(([^)]+)\))?:\s*(\d{1,3}(?:\.\d+)?)% (used|left)(?:\s*·\s*resets (.+))?/#),
                  let percent = Double(m.3), (0...100).contains(percent) else { throw Failure.invalidReport }

            let kind: WindowKind
            var model: QuotaWindow.ModelBucket?
            switch (String(m.1), m.2?.lowercased() ?? "") {
            case ("session", ""): kind = .fiveHour
            case ("week", ""), ("week", "all models"): kind = .sevenDay
            case ("week", "opus"), ("week", "opus only"): kind = .sevenDayOpus
            case ("week", "sonnet"), ("week", "sonnet only"): kind = .sevenDaySonnet
            case ("week", "fable"), ("week", "fable only"):
                kind = .modelBucket
                model = .init(id: "claude-fable-week", label: "Fable · 7d", group: nil)
            default: continue  // Never reinterpret an unknown model as a plan-wide limit.
            }
            let used = m.4 == "used" ? percent : 100 - percent
            let reset = m.5.flatMap { resetDate(String($0), now: now, session: kind == .fiveHour) }
            let window = QuotaWindow(usedPercent: used, resetsAt: reset, kind: kind, modelBucket: model)
            guard seen.insert(window.displayIdentifier).inserted else { throw Failure.invalidReport }
            windows.append(window)
        }
        guard windows.contains(where: { $0.kind == .fiveHour || $0.kind == .sevenDay }) else {
            throw Failure.invalidReport
        }
        return QuotaSnapshot(tool: .claudeCode, plan: nil, windows: windows, confidence: .fresh,
                             source: source, updatedAt: now)
    }

    // CLI reset times have minute precision, a time zone and sometimes no date or year.
    // Do not schedule alerts for dates we cannot determine.
    private static func resetDate(_ text: String, now: Date, session: Bool) -> Date? {
        guard let m = text.wholeMatch(of: #/(?:(\w{3}) (\d{1,2}) at )?(\d{1,2})(?::(\d{2}))?\s*(am|pm)? \(([^)]+)\)/#),
              let zone = TimeZone(identifier: String(m.6)), var hour = Int(m.3) else { return nil }
        if let period = m.5 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (period == "pm" ? 12 : 0)
        }
        let minute = m.4.flatMap { Int($0) } ?? 0
        guard hour < 24 && minute < 60 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = zone
        var components = DateComponents(hour: hour, minute: minute, second: 0)
        if let month = m.1, let day = m.2 {
            guard let index = calendar.shortMonthSymbols.firstIndex(of: String(month)),
                  let d = Int(day), (1...31).contains(d) else { return nil }
            components.month = index + 1
            components.day = d
        } else if !session { return nil }
        guard let date = calendar.nextDate(after: now, matching: components, matchingPolicy: .strict),
              date.timeIntervalSince(now) <= (session ? 5 * 3600 : 7 * 86400) + 60 else { return nil }
        return date
    }
}
#endif
