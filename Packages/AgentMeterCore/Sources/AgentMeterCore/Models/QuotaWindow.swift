import Foundation

/// 单个额度窗口的状态。
///
/// **口径统一:内部一律存"已用 %"(`usedPercent`),UI 层才换算成"剩余"。**
/// Claude 端点的 `utilization` 本就是已用 %,直接入库;将来接 Codex(返回 remaining)
/// 时必须在其 adapter 里转成已用再构造本结构(见 TECHNICAL_DESIGN §2.3 / CLAUDE.md 铁律 3)。
public struct QuotaWindow: Codable, Sendable, Equatable {
    /// 已用百分比,0–100。
    public let usedPercent: Double
    /// 该窗口的重置时刻。Claude 的 5 小时是滚动窗口,这个值会变,倒计时要实时算。
    public let resetsAt: Date?
    public let kind: WindowKind

    /// Antigravity returns several distinct quota buckets for the same period.
    public struct AntigravityBucket: Codable, Sendable, Equatable {
        public let id: String
        public let group: String
        public let label: String

        public init(id: String, group: String, label: String) {
            self.id = id
            self.group = group
            self.label = label
        }
    }

    /// Model-scoped quota metadata for providers like Gemini CLI that expose
    /// separate remaining percentages and reset times per model.
    public struct ModelBucket: Codable, Sendable, Equatable {
        public let id: String
        public let label: String
        public let group: String?

        public init(id: String, label: String, group: String? = nil) {
            self.id = id
            self.label = label
            self.group = group
        }
    }

    public let antigravityBucket: AntigravityBucket?
    public let modelBucket: ModelBucket?

    public init(usedPercent: Double, resetsAt: Date?, kind: WindowKind,
                antigravityBucket: AntigravityBucket? = nil,
                modelBucket: ModelBucket? = nil) {
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetsAt = resetsAt
        self.kind = kind
        self.antigravityBucket = antigravityBucket
        self.modelBucket = modelBucket
    }

    public var displayIdentifier: String {
        modelBucket?.id ?? antigravityBucket?.id ?? kind.rawValue
    }

    /// 剩余百分比,0–100。UI 展示用。
    public var remainingPercent: Double {
        max(0, min(100, 100 - usedPercent))
    }
}
