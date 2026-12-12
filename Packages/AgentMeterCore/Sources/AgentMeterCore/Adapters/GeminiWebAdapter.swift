import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum GeminiUsageSource: String, Codable, CaseIterable, Sendable {
    case web
    case cli
}

public enum GeminiWebCookieSource: String, Codable, CaseIterable, Sendable {
    case auto
    case manual
}

/// Device-local preferences for Gemini collection. Never includes cookie values or OAuth tokens.
public enum GeminiPreferences {
    public static let usageSourceKey = "gemini.usageSource"
    public static let cookieSourceKey = "gemini.webCookieSource"
    public static let profileKey = "gemini.chromeProfile"

    public static func usageSource(defaults: UserDefaults = .standard) -> GeminiUsageSource {
        GeminiUsageSource(rawValue: defaults.string(forKey: usageSourceKey) ?? "") ?? .web
    }

    public static func cookieSource(defaults: UserDefaults = .standard) -> GeminiWebCookieSource {
        GeminiWebCookieSource(rawValue: defaults.string(forKey: cookieSourceKey) ?? "") ?? .auto
    }
}

/// Validates and normalizes pasted or imported Cookie headers before persistence or network use.
public enum GeminiWebCookieHeader {
    private static let nameCharacters = CharacterSet(
        charactersIn: "!#$%&'*+-.^_\u{0060}|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    )

    public static func normalize(_ input: String) throws -> String {
        guard !input.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              input.utf8.count <= 64 * 1024 else {
            throw GeminiWebAdapter.FetchError.invalidCookie
        }
        var text = input.trimmingCharacters(in: .whitespaces)
        if text.lowercased().hasPrefix("cookie:") {
            text = String(text.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty else {
            throw GeminiWebAdapter.FetchError.missingCookie
        }

        let rawParts = text.split(separator: ";", omittingEmptySubsequences: false)
        let parts: [Substring]
        if let last = rawParts.last,
           last.trimmingCharacters(in: .whitespaces).isEmpty,
           rawParts.count > 1 {
            parts = Array(rawParts.dropLast())
        } else {
            parts = rawParts
        }

        var pairs: [String] = []
        for part in parts {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "=") else {
                throw GeminiWebAdapter.FetchError.invalidCookie
            }
            let name = String(pair[..<equals]).trimmingCharacters(in: .whitespaces)
            let value = String(pair[pair.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty,
                  name.unicodeScalars.allSatisfy({ nameCharacters.contains($0) }),
                  !value.isEmpty,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7e }) else {
                throw GeminiWebAdapter.FetchError.invalidCookie
            }
            pairs.append("\(name)=\(value)")
        }

        guard !pairs.isEmpty else {
            throw GeminiWebAdapter.FetchError.invalidCookie
        }
        return pairs.joined(separator: "; ")
    }
}

/// Fetches 5-hour and weekly quota limits from `gemini.google.com/usage` (shared with the
/// Gemini Mac app) via its cookie-authenticated Relay GraphQL endpoint.
///
/// Separate from both Google Antigravity (`agy`) and Gemini CLI (`~/.gemini/oauth_creds.json`).
public struct GeminiWebAdapter: Sendable {
    public static let source = "gemini_web_usage_graphql"
    public static let usagePageURL = URL(string: "https://gemini.google.com/usage")!
    public static let queryPath = "/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery"
    public static let querySignature = "2/dWbCvkVB0X16r9NPnxifeOAAqdCqMf0xeWvau9yPy7g="
    public static let queryVariables =
        #"{"g1Request":{"entrypoints":["GEMINI_USAGE_SETTINGS_UPGRADE_BANNER"]},"workspaceRequest":{"recommendationsForSurfaceRequests":[]}}"#

    private static let unreservedQueryCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~"
    )

    public static func encodeQueryComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreservedQueryCharacters) ?? value
    }

    public static var executeQueryURL: URL {
        let signature = encodeQueryComponent(querySignature)
        let variables = encodeQueryComponent(queryVariables)
        return URL(
            string: "https://gemini.google.com\(queryPath)?query_signature=\(signature)&variables=\(variables)"
        )!
    }

    public enum FetchError: Error, Sendable, Equatable {
        case missingCookie
        case accessDenied
        case invalidCookie
        case authExpired
        case noUsageWindows
        case transport
        case httpStatus(Int)
        case decode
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

    // MARK: - Network Fetch

    public func fetch(
        cookie: String,
        coordinator: SubscriptionRequestCoordinator = .shared,
        send: SubscriptionRequestCoordinator.Sender? = nil,
        now: Date = Date()
    ) async throws -> QuotaSnapshot {
        let normalized = try GeminiWebCookieHeader.normalize(cookie)
        var request = URLRequest(url: Self.executeQueryURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(normalized, forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.usagePageURL.absoluteString, forHTTPHeaderField: "Referer")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await coordinator.data(
                for: request,
                service: Self.source,
                credentialIdentity: normalized,
                send: send ?? Self.defaultSend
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
        if http.statusCode == 401 || http.statusCode == 403 || (300...399).contains(http.statusCode) {
            throw FetchError.authExpired
        }
        guard http.statusCode == 200 else {
            throw FetchError.httpStatus(http.statusCode)
        }
        guard data.count <= 2 * 1024 * 1024 else {
            throw FetchError.decode
        }
        return try parse(data: data, now: now)
    }

    // MARK: - Pure Parsing

    public func parse(data: Data, now: Date = Date()) throws -> QuotaSnapshot {
        let text = String(decoding: data, as: UTF8.self)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") {
            throw FetchError.authExpired
        }

        let cleaned: String
        if trimmed.hasPrefix(")]}'") {
            cleaned = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            cleaned = trimmed
        }

        guard let results = try? JSONSerialization.jsonObject(with: Data(cleaned.utf8)) as? [Any] else {
            throw FetchError.decode
        }
        let dataObjects = results.compactMap { ($0 as? [String: Any])?["data"] as? [String: Any] }
        guard !dataObjects.isEmpty,
              let viewerContainer = dataObjects.first(where: { $0.keys.contains("viewer") }) else {
            throw FetchError.decode
        }
        if viewerContainer["viewer"] is NSNull {
            throw FetchError.authExpired
        }
        guard let viewer = viewerContainer["viewer"] as? [String: Any],
              let rpcs = viewer["rpcs"] as? [String: Any],
              let usage = rpcs["getUsageInfo"] as? [String: Any],
              let pools = usage["pools"] as? [Any] else {
            throw FetchError.decode
        }

        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        let isoFractional = ISO8601DateFormatter()
        isoFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let poolDicts = pools.compactMap { $0 as? [String: Any] }
        func window(for poolType: String, kind: WindowKind) -> QuotaWindow? {
            guard let pool = poolDicts.first(where: { ($0["poolType"] as? String) == poolType }),
                  let fraction = Self.numericDouble(pool["percentageUsed"]),
                  fraction.isFinite,
                  fraction >= 0 else {
                return nil
            }
            let rawReset = (pool["gxu"] as? [String: Any])?["windowRefreshesAt"] as? String
            let resetsAt = rawReset.flatMap { text -> Date? in
                let trimmedDate = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return isoFractional.date(from: trimmedDate) ?? isoPlain.date(from: trimmedDate)
            }
            return QuotaWindow(
                usedPercent: min(100, max(0, fraction * 100)),
                resetsAt: resetsAt,
                kind: kind
            )
        }

        let windows = [
            window(for: "GXU_FIVE_HOURLY", kind: .fiveHour),
            window(for: "GXU_WEEKLY", kind: .sevenDay),
        ].compactMap { $0 }

        guard !windows.isEmpty else {
            throw FetchError.noUsageWindows
        }

        let plan: String?
        switch (usage["subscriptionTier"] as? String)?.uppercased() {
        case "TIER1": plan = "Pro"
        case "TIER2": plan = "Ultra"
        default: plan = nil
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
        case FetchError.authExpired:
            return .authExpired
        case FetchError.missingCookie, FetchError.accessDenied, FetchError.invalidCookie:
            return .credentialReadFailed
        case FetchError.transport:
            return .networkFailure
        case FetchError.httpStatus, FetchError.noUsageWindows:
            return .endpointFailure
        case FetchError.decode:
            return .responseChanged
        case let failure as ProviderRequestFailure:
            return failure.reason
        default:
            return .unknownFailure
        }
    }

    private static func numericDouble(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber else { return nil }
        #if canImport(CoreFoundation)
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        #endif
        return number.doubleValue
    }
}
