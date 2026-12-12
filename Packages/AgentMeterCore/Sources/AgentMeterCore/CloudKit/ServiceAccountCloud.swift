import CloudKit
import Foundation

/// One publishing Mac per iCloud account. An empty array supersedes deleted
/// profiles. The original per-tool records remain readable by older clients.
public struct ServiceAccountCloud: Sendable {
    public static let recordType = "ServiceAccountQuotaCatalog"
    public static let maxPayloadBytes = 1_048_576
    public static let maxAccounts = 32
    public static let maxWindowsPerAccount = 32

    public struct Catalog: Codable, Equatable, Sendable {
        public let revision: Date
        public let accounts: [ServiceAccountDisplay]

        public init(revision: Date, accounts: [ServiceAccountDisplay]) throws {
            self.revision = revision
            self.accounts = accounts
            try validate()
        }

        public func validate() throws {
            let tools = Set(PlanProviderKind.allCases.map { $0.toolKind.rawValue })
            guard revision.timeIntervalSince1970.isFinite,
                  accounts.count <= ServiceAccountCloud.maxAccounts,
                  Set(accounts.map(\.id)).count == accounts.count,
                  accounts.allSatisfy({ account in
                      let trimmed = account.name.trimmingCharacters(in: .whitespacesAndNewlines)
                      return account.device == .mac
                          && tools.contains(account.provider)
                          && !trimmed.isEmpty
                          && account.name.count <= 64
                          && account.amounts.isEmpty
                          && (account.updatedAt?.timeIntervalSince1970.isFinite ?? true)
                          && account.windows.count <= ServiceAccountCloud.maxWindowsPerAccount
                          && account.windows.allSatisfy {
                              $0.usedPercent.isFinite
                                  && (0...100).contains($0.usedPercent)
                                  && ($0.resetsAt?.timeIntervalSince1970.isFinite ?? true)
                          }
                          && (account.confidence != .fresh || !account.windows.isEmpty)
                  }) else {
                throw Failure.invalid
            }
        }
    }

    public enum Failure: Error { case invalid, conflict, accountChanged }
    private static let disallowedCloudProviders: Set<String> = Set(
        ManualProviderKind.allCases.filter { $0.category == .billing }.map(\.rawValue)
        + [
            ToolKind.deepSeek.rawValue,
            ToolKind.openRouter.rawValue,
            ToolKind.grok.rawValue,
            "xAI",
            "kimiAPI",
            "openAIAPI",
            "anthropicAPI",
            "cursorTeam",
            "typesafe",
            "perplexity",
        ]
    )

    private struct RawCatalog: Decodable {
        let revision: Date
        let accounts: [DecodedAccount]
    }

    private struct DecodedAccount: Decodable {
        let id: UUID
        let display: ServiceAccountDisplay?

        enum CodingKeys: String, CodingKey {
            case id, name, provider, device, updatedAt, amounts
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            let name = try container.decode(String.self, forKey: .name)
            let provider = try container.decode(String.self, forKey: .provider)
            let device = try container.decode(QuotaCollectorDevice.self, forKey: .device)
            let updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
            let amounts = try container.decode([ServiceAccountDisplay.Amount].self, forKey: .amounts)

            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedProvider = provider.trimmingCharacters(in: .whitespacesAndNewlines)
            guard device == .mac,
                  !trimmedName.isEmpty,
                  name.count <= 64,
                  !trimmedProvider.isEmpty,
                  amounts.isEmpty,
                  updatedAt?.timeIntervalSince1970.isFinite ?? true,
                  !ServiceAccountCloud.disallowedCloudProviders.contains(provider),
                  !ServiceAccountCloud.disallowedCloudProviders.contains(trimmedProvider) else {
                throw Failure.invalid
            }

            let supportedTools = Set(PlanProviderKind.allCases.map { $0.toolKind.rawValue })
            if supportedTools.contains(provider) {
                display = try ServiceAccountDisplay(from: decoder)
            } else {
                display = nil
            }
        }
    }

    public let containerIdentifier: String
    private var container: CKContainer { CKContainer(identifier: containerIdentifier) }
    private let id = CKRecord.ID(recordName: "named-quotas-mac")

    public init(containerIdentifier: String = CloudKitSync.defaultContainerIdentifier) {
        self.containerIdentifier = containerIdentifier
    }

    public func accountID() async throws -> String {
        guard try await container.accountStatus() == .available else {
            throw CKError(.notAuthenticated)
        }
        return try await container.userRecordID().recordName
    }

    private func record() async throws -> CKRecord? {
        do { return try await container.privateCloudDatabase.record(for: id) }
        catch let error as CKError where error.code == .unknownItem { return nil }
    }

    func decode(_ record: CKRecord) throws -> Catalog {
        guard record.recordType == Self.recordType,
              let value = record["payloadJSON"] as? String,
              value.utf8.count <= Self.maxPayloadBytes else {
            throw Failure.invalid
        }
        let raw = try JSONDecoder().decode(RawCatalog.self, from: Data(value.utf8))
        guard raw.revision.timeIntervalSince1970.isFinite,
              raw.accounts.count <= Self.maxAccounts,
              Set(raw.accounts.map(\.id)).count == raw.accounts.count else {
            throw Failure.invalid
        }
        return try Catalog(revision: raw.revision, accounts: raw.accounts.compactMap(\.display))
    }

    func shouldOverwrite(existing: CKRecord?, with catalog: Catalog) -> Bool {
        guard let existing else { return true }
        do {
            return try decode(existing).revision < catalog.revision
        } catch {
            // Overwrite corrupted or incompatible server records so the publisher can self-heal.
            return true
        }
    }

    public func fetch() async throws -> Catalog? {
        try await record().map(decode)
    }

    public func save(_ catalog: Catalog, accountID owner: String) async throws {
        try catalog.validate()
        let payload = String(decoding: try JSONEncoder().encode(catalog), as: UTF8.self)
        for _ in 0..<4 {
            guard try await accountID() == owner else { throw Failure.accountChanged }
            let existing = try await record()
            guard shouldOverwrite(existing: existing, with: catalog) else { return }
            let next = existing ?? CKRecord(recordType: Self.recordType, recordID: id)
            next["payloadJSON"] = payload as CKRecordValue
            do { _ = try await container.privateCloudDatabase.save(next); return }
            catch let error as CKError where error.code == .serverRecordChanged { continue }
        }
        throw Failure.conflict
    }
}
