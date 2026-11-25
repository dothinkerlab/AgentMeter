import Foundation

/// Only these display values can leave the collecting device. The UUID identifies
/// an AgentMeter connection, independently of the upstream login and its name.
public struct ServiceAccountDisplay: Codable, Equatable, Identifiable, Sendable {
    public struct Amount: Codable, Equatable, Sendable {
        public let label: String
        public let value: String
        public let currency: String

        public init(_ label: String, _ value: String, _ currency: String) {
            self.label = label
            self.value = value
            self.currency = currency
        }
    }

    public var id: UUID
    public var name: String
    public var provider: String
    public var device: QuotaCollectorDevice
    public var updatedAt: Date?
    public var confidence: DataConfidence
    public var windows: [QuotaWindow]
    public var amounts: [Amount]

    public init(id: UUID = UUID(), name: String, provider: String, device: QuotaCollectorDevice) {
        self.id = id
        self.name = name
        self.provider = provider
        self.device = device
        confidence = .unknown
        windows = []
        amounts = []
    }

    public var providerName: String {
        switch provider {
        case "openAIAPI": "OpenAI API"
        case "anthropicAPI": "Anthropic API"
        case "kimiAPI": "Kimi API"
        case "xAI": "xAI API"
        default: ToolKind(rawValue: provider).map { BrandPresentation.displayName(for: $0) } ?? provider
        }
    }

    public mutating func apply(_ snapshot: QuotaSnapshot) {
        guard snapshot.tool.rawValue == provider else { markStale(); return }
        guard snapshot.confidence != .unknown else { markStale(); return }
        windows = snapshot.windows
        updatedAt = snapshot.updatedAt
        confidence = snapshot.confidence
    }

    public mutating func markStale() {
        confidence = updatedAt == nil ? .unknown : .stale
    }

    public func isStale(at now: Date = Date()) -> Bool {
        confidence != .fresh || updatedAt.map { now.timeIntervalSince($0) >= 900 } != false
    }
}

public enum MultipleAccountAccess {
    public static let preferenceKey = "serviceAccounts.enabled"
    /// Switch to .pro when paid access launches. Existing primary accounts
    /// continue using their original collection and storage paths.
    public enum Availability: Sendable { case included, pro }
    public static let availability: Availability = .included
    public static func allows(hasPro: Bool, availability: Availability = Self.availability) -> Bool {
        availability == .included || hasPro
    }
}
