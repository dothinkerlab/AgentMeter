import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(macOS)
import CoreFoundation
import Darwin
#endif

/// Read-only quota adapter for Google's Gemini CLI (`~/.gemini/oauth_creds.json`).
///
/// Separate from Google Antigravity (`agy`). AgentMeter never stores or uses
/// refresh/ID tokens and never writes back to `~/.gemini/`.
public struct GeminiCLIAdapter: Sendable {
    public static let source = "gemini_cli_oauth_quota"
    public static let loadCodeAssistURL = URL(
        string: "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
    )!
    public static let retrieveUserQuotaURL = URL(
        string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota"
    )!

    public struct Credentials: Sendable, Equatable {
        public let accessToken: String
        public let expiresAt: Date?
        public let projectID: String?

        public init(accessToken: String, expiresAt: Date? = nil, projectID: String? = nil) {
            self.accessToken = accessToken
            self.expiresAt = expiresAt
            self.projectID = projectID
        }
    }

    public enum FetchError: Error, Sendable, Equatable {
        case notFound
        case unsupportedAuthType(String)
        case credentialReadFailed
        case tokenExpired
        case unauthorized
        case transport
        case httpStatus(Int)
        case decode
    }

    public struct LoadCodeAssistResult: Sendable, Equatable {
        public let projectID: String?
        public let plan: String?

        public init(projectID: String? = nil, plan: String? = nil) {
            self.projectID = projectID
            self.plan = plan
        }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let redirectDelegate = NoRedirectDelegate()
    private static let ephemeralSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration, delegate: redirectDelegate, delegateQueue: nil)
    }()

    public static let defaultSend: SubscriptionRequestCoordinator.Sender = { request in
        try await ephemeralSession.data(for: request)
    }

    public init() {}

    // MARK: - Local Read-Only Credentials

    #if os(macOS)
    public func resolveCredentials(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date()
    ) throws -> Credentials {
        let geminiDir = home.appendingPathComponent(".gemini", isDirectory: true)
        let settingsURL = geminiDir.appendingPathComponent("settings.json")
        if let settingsData = try? Self.readBoundedRegularFile(at: settingsURL),
           let settingsRoot = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any],
           let authType = Self.extractAuthType(from: settingsRoot),
           Self.unsupportedAuthTypes.contains(authType.lowercased()) {
            throw FetchError.unsupportedAuthType(authType)
        }

        let credsURL = geminiDir.appendingPathComponent("oauth_creds.json")
        guard let credsData = try Self.readBoundedRegularFile(at: credsURL) else {
            throw FetchError.notFound
        }
        guard let root = try? JSONSerialization.jsonObject(with: credsData) as? [String: Any],
              let rawToken = root["access_token"] as? String else {
            throw FetchError.credentialReadFailed
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw FetchError.credentialReadFailed
        }

        let expiresAt = Self.parseExpiryDate(from: root["expiry_date"])
        if let expiresAt, expiresAt <= now {
            throw FetchError.tokenExpired
        }

        return Credentials(accessToken: token, expiresAt: expiresAt, projectID: nil)
    }

    private static let unsupportedAuthTypes: Set<String> = [
        "gemini-api-key",
        "vertex-ai",
        "compute-default-credentials",
    ]

    private static func extractAuthType(from root: [String: Any]) -> String? {
        if let security = root["security"] as? [String: Any],
           let auth = security["auth"] as? [String: Any],
           let selected = (auth["selectedType"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !selected.isEmpty {
            return selected
        }
        if let legacy = (root["selectedAuthType"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            return legacy
        }
        return nil
    }

    private static func parseExpiryDate(from raw: Any?) -> Date? {
        guard let raw, !(raw is NSNull) else { return nil }
        let numeric: Double?
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            numeric = number.doubleValue
        } else if let text = raw as? String {
            numeric = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            numeric = nil
        }
        guard let value = numeric, value.isFinite, value > 0 else { return nil }
        let seconds = value > 1_000_000_000_000 ? value / 1000 : value
        return Date(timeIntervalSince1970: seconds)
    }

    private static func readBoundedRegularFile(at url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw FetchError.credentialReadFailed
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        let capacity = 256 * 1024
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= capacity else {
            throw FetchError.credentialReadFailed
        }
        do {
            guard let data = try handle.read(upToCount: capacity + 1),
                  data.count <= capacity else {
                throw FetchError.credentialReadFailed
            }
            return data
        } catch let failure as FetchError {
            throw failure
        } catch {
            throw FetchError.credentialReadFailed
        }
    }
    #endif

    // MARK: - Network Fetch

    public func fetch(
        credentials: Credentials,
        coordinator: SubscriptionRequestCoordinator = .shared,
        send: SubscriptionRequestCoordinator.Sender? = nil,
        now: Date = Date()
    ) async throws -> QuotaSnapshot {
        if let expiresAt = credentials.expiresAt, expiresAt <= now {
            throw FetchError.tokenExpired
        }
        let sender = send ?? Self.defaultSend

        let loadBody = Data(
            #"{"metadata":{"ideType":"IDE_UNSPECIFIED","platform":"PLATFORM_UNSPECIFIED","pluginType":"GEMINI"}}"#
                .utf8
        )
        let loadData = try await sendJSONRequest(
            url: Self.loadCodeAssistURL,
            body: loadBody,
            accessToken: credentials.accessToken,
            coordinator: coordinator,
            send: sender
        )
        let loaded = parseLoadCodeAssist(data: loadData)
        let projectID = credentials.projectID ?? loaded.projectID

        let quotaBody: Data
        if let projectID, !projectID.isEmpty {
            quotaBody = try JSONSerialization.data(withJSONObject: ["project": projectID])
        } else {
            quotaBody = Data("{}".utf8)
        }
        let quotaData = try await sendJSONRequest(
            url: Self.retrieveUserQuotaURL,
            body: quotaBody,
            accessToken: credentials.accessToken,
            coordinator: coordinator,
            send: sender
        )
        return try parseQuotaResponse(data: quotaData, plan: loaded.plan, now: now)
    }

    private func sendJSONRequest(
        url: URL,
        body: Data,
        accessToken: String,
        coordinator: SubscriptionRequestCoordinator,
        send: @escaping SubscriptionRequestCoordinator.Sender
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = body
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await coordinator.data(
                for: request,
                service: Self.source,
                credentialIdentity: accessToken,
                send: send
            )
        } catch let failure as ProviderRequestFailure {
            throw failure
        } catch let error as FetchError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FetchError.transport
        }

        guard let http = response as? HTTPURLResponse else {
            throw FetchError.transport
        }
        if (300...399).contains(http.statusCode) {
            throw FetchError.transport
        }
        switch http.statusCode {
        case 200...299:
            return data
        case 401, 403:
            throw FetchError.unauthorized
        default:
            throw FetchError.httpStatus(http.statusCode)
        }
    }

    // MARK: - Pure Parsing

    public func parseLoadCodeAssist(data: Data) -> LoadCodeAssistResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return LoadCodeAssistResult()
        }

        let projectID: String?
        if let raw = (root["cloudaicompanionProject"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            projectID = raw
        } else if let object = root["cloudaicompanionProject"] as? [String: Any],
                  let raw = (object["id"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty {
            projectID = raw
        } else {
            projectID = nil
        }

        let plan: String?
        if let tier = root["currentTier"] as? [String: Any] {
            let tierID = (tier["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tierName = (tier["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            plan = Self.displayTier(id: tierID, name: tierName)
        } else {
            plan = nil
        }

        return LoadCodeAssistResult(projectID: projectID, plan: plan)
    }

    public func parseQuotaResponse(
        data: Data,
        plan: String? = nil,
        now: Date = Date()
    ) throws -> QuotaSnapshot {
        let response: QuotaResponse
        do {
            response = try JSONDecoder().decode(QuotaResponse.self, from: data)
        } catch {
            throw FetchError.decode
        }
        guard let wireBuckets = response.buckets, !wireBuckets.isEmpty else {
            throw FetchError.decode
        }

        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let validBuckets = wireBuckets.compactMap { bucket -> ParsedBucket? in
            guard let rawID = bucket.modelId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawID.isEmpty,
                  let fraction = bucket.remainingFraction,
                  fraction.isFinite,
                  (0...1).contains(fraction) else {
                return nil
            }
            let resetAt = bucket.resetTime.flatMap { text -> Date? in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return isoFractional.date(from: trimmed) ?? isoPlain.date(from: trimmed)
            }
            return ParsedBucket(modelId: rawID, remainingFraction: fraction, resetsAt: resetAt)
        }
        guard !validBuckets.isEmpty else {
            throw FetchError.decode
        }

        let hasNonVertex = validBuckets.contains { !$0.modelId.lowercased().hasSuffix("_vertex") }
        let scoped = hasNonVertex
            ? validBuckets.filter { !$0.modelId.lowercased().hasSuffix("_vertex") }
            : validBuckets

        var byModel: [String: ParsedBucket] = [:]
        for candidate in scoped {
            let key = Self.normalizedKey(for: candidate.modelId, stripVertex: !hasNonVertex)
            if let existing = byModel[key] {
                if Self.shouldReplace(existing: existing, candidate: candidate) {
                    byModel[key] = candidate
                }
            } else {
                byModel[key] = candidate
            }
        }

        let sorted = byModel.values.sorted { lhs, rhs in
            Self.sortRank(lhs.modelId) < Self.sortRank(rhs.modelId)
        }
        guard !sorted.isEmpty else {
            throw FetchError.decode
        }

        let windows = sorted.map { bucket -> QuotaWindow in
            let usedPercent = max(0, min(100, (1 - bucket.remainingFraction) * 100))
            let label = Self.formatModelLabel(bucket.modelId)
            let group = Self.modelGroup(bucket.modelId)
            return QuotaWindow(
                usedPercent: usedPercent,
                resetsAt: bucket.resetsAt,
                kind: .modelBucket,
                modelBucket: QuotaWindow.ModelBucket(
                    id: bucket.modelId,
                    label: label,
                    group: group
                )
            )
        }

        return QuotaSnapshot(
            tool: .gemini,
            plan: plan,
            windows: windows,
            confidence: .fresh,
            collectedBy: .mac,
            source: Self.source,
            updatedAt: now
        )
    }

    public static func staleReason(for error: Error) -> QuotaStaleReason {
        switch error {
        case FetchError.tokenExpired, FetchError.unauthorized:
            return .authExpired
        case FetchError.notFound, FetchError.unsupportedAuthType, FetchError.credentialReadFailed:
            return .credentialReadFailed
        case FetchError.transport:
            return .networkFailure
        case FetchError.httpStatus:
            return .endpointFailure
        case FetchError.decode:
            return .responseChanged
        case let failure as ProviderRequestFailure:
            return failure.reason
        default:
            return .unknownFailure
        }
    }

    // MARK: - Formatting & Normalization

    static func displayTier(id: String?, name: String?) -> String? {
        if let id, !id.isEmpty {
            switch id.lowercased() {
            case "free-tier": return "Free"
            case "legacy-tier": return "Legacy"
            case "standard-tier": return "Standard"
            case "enterprise-tier": return "Enterprise"
            case "g1-pro-tier": return "AI Pro"
            case "g1-ultra-tier": return "AI Ultra"
            default: break
            }
        }
        if let name, !name.isEmpty {
            return name
        }
        if let id, !id.isEmpty {
            return id.replacingOccurrences(of: "-", with: " ").capitalized
        }
        return nil
    }

    static func formatModelLabel(_ modelId: String) -> String {
        let cleaned = stripVertexSuffix(modelId)
        var tokens = cleaned.split(separator: "-").map(String.init)
        let suffixTags: Set<String> = ["preview", "exp", "latest"]
        while tokens.count > 1, let last = tokens.last, suffixTags.contains(last.lowercased()) {
            tokens.removeLast()
        }
        let formatted = tokens.map { token -> String in
            switch token.lowercased() {
            case "gemini": return "Gemini"
            case "pro": return "Pro"
            case "flash": return "Flash"
            case "lite": return "Lite"
            case "ultra": return "Ultra"
            case "nano": return "Nano"
            case "thinking": return "Thinking"
            default:
                if token.first?.isNumber == true { return token }
                return token.capitalized
            }
        }
        return formatted.isEmpty ? cleaned : formatted.joined(separator: " ")
    }

    static func modelGroup(_ modelId: String) -> String? {
        let lower = stripVertexSuffix(modelId).lowercased()
        if lower.contains("flash") && lower.contains("lite") { return "Flash Lite" }
        if lower.contains("flash") { return "Flash" }
        if lower.contains("pro") { return "Pro" }
        return nil
    }

    private struct SortKey: Comparable {
        let family: Int
        let major: Int
        let minor: Int
        let id: String

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            if lhs.family != rhs.family { return lhs.family < rhs.family }
            if lhs.major != rhs.major { return lhs.major > rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor > rhs.minor }
            return lhs.id < rhs.id
        }
    }

    private static func sortRank(_ modelId: String) -> SortKey {
        let cleaned = stripVertexSuffix(modelId).lowercased()
        let family: Int
        if cleaned.contains("pro") && !cleaned.contains("flash") {
            family = 0
        } else if cleaned.contains("flash") && !cleaned.contains("lite") {
            family = 1
        } else if cleaned.contains("flash") && cleaned.contains("lite") {
            family = 2
        } else {
            family = 3
        }
        let (major, minor) = extractVersion(from: cleaned)
        return SortKey(family: family, major: major, minor: minor, id: cleaned)
    }

    private static func extractVersion(from modelId: String) -> (Int, Int) {
        let tokens = modelId.split(whereSeparator: { $0 == "-" || $0 == "_" })
        for token in tokens {
            let parts = token.split(separator: ".")
            if let first = parts.first, let major = Int(first) {
                let minor = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
                return (major, minor)
            }
        }
        return (0, 0)
    }

    private static func stripVertexSuffix(_ modelId: String) -> String {
        if modelId.lowercased().hasSuffix("_vertex"), modelId.count > 7 {
            return String(modelId.dropLast(7))
        }
        return modelId
    }

    private static func normalizedKey(for modelId: String, stripVertex: Bool) -> String {
        let base = stripVertex ? stripVertexSuffix(modelId) : modelId
        return base.lowercased()
    }

    private static func shouldReplace(existing: ParsedBucket, candidate: ParsedBucket) -> Bool {
        if candidate.remainingFraction != existing.remainingFraction {
            return candidate.remainingFraction < existing.remainingFraction
        }
        switch (existing.resetsAt, candidate.resetsAt) {
        case (nil, .some):
            return true
        case let (.some(lhs), .some(rhs)):
            return rhs < lhs
        default:
            return false
        }
    }

    private struct ParsedBucket {
        let modelId: String
        let remainingFraction: Double
        let resetsAt: Date?
    }

    private struct QuotaResponse: Decodable {
        let buckets: [WireBucket]?
    }

    private struct WireBucket: Decodable {
        let modelId: String?
        let remainingFraction: Double?
        let resetTime: String?

        enum CodingKeys: String, CodingKey {
            case modelId
            case remainingFraction
            case resetTime
        }

        init(from decoder: Decoder) throws {
            let values = try? decoder.container(keyedBy: CodingKeys.self)
            modelId = try? values?.decode(String.self, forKey: .modelId)
            remainingFraction = try? values?.decode(Double.self, forKey: .remainingFraction)
            resetTime = try? values?.decode(String.self, forKey: .resetTime)
        }
    }
}
