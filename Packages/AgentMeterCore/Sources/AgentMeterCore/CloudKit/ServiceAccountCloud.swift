import CloudKit
import Foundation

/// One publishing Mac per iCloud account. An empty array supersedes deleted
/// profiles. The original per-tool records remain readable by older clients.
public struct ServiceAccountCloud {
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
            guard Set(accounts.map(\.id)).count == accounts.count,
                  accounts.allSatisfy({ $0.device == .mac && tools.contains($0.provider)
                      && !$0.name.isEmpty && $0.name.count <= 64 && $0.amounts.isEmpty }) else {
                throw Failure.invalid
            }
        }
    }

    public enum Failure: Error { case invalid, conflict, accountChanged }
    private let container = CKContainer(identifier: CloudKitSync.defaultContainerIdentifier)
    private let id = CKRecord.ID(recordName: "named-quotas-mac")
    public init() {}

    public func accountID() async throws -> String {
        try await container.userRecordID().recordName
    }

    private func record() async throws -> CKRecord? {
        do { return try await container.privateCloudDatabase.record(for: id) }
        catch let error as CKError where error.code == .unknownItem { return nil }
    }

    private func decode(_ record: CKRecord) throws -> Catalog {
        guard let value = record["payloadJSON"] as? String else { throw Failure.invalid }
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(value.utf8))
        try catalog.validate()
        return catalog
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
            if let existing, try decode(existing).revision >= catalog.revision { return }
            let next = existing ?? CKRecord(recordType: "ServiceAccountQuotaCatalog", recordID: id)
            next["payloadJSON"] = payload as CKRecordValue
            do { _ = try await container.privateCloudDatabase.save(next); return }
            catch let error as CKError where error.code == .serverRecordChanged { continue }
        }
        throw Failure.conflict
    }
}
