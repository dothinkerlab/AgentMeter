import AgentMeterCore
import CloudKit
import SwiftUI

/// Private journal for additional accounts. Primary connections keep their legacy identifiers.
struct ServiceAccountRecord: Codable, Identifiable {
    var id: UUID { display.id }
    var display: ServiceAccountDisplay
    var key = ""
    var secondary = ""
    var region = ProviderRegion.global
    var lastAttempt: Date?
}

@MainActor
final class ServiceAccounts: ObservableObject {
    static let shared = ServiceAccounts()
    private let storage: String
    @Published private(set) var records: [ServiceAccountRecord] = []
    @Published private(set) var enabled: Bool
    @Published private(set) var busy = Set<UUID>()
    @Published var error: String?
    private var loaded = false
    private var epoch = UUID()
    private var observer: NSObjectProtocol?
    private let defaults: UserDefaults
    private let distributes: Bool
    private let fetchAccount: @MainActor (ServiceAccountRecord, AccountRefreshTrigger) async throws -> ServiceAccountDisplay
    var displays: [ServiceAccountDisplay] {
        enabled ? records.map(\.display) : []
    }

    init(storage: String = ProviderCredentialStore.Kind.serviceAccounts.rawValue, defaults: UserDefaults = .standard,
         distributes: Bool = true,
         fetchAccount: @escaping @MainActor (ServiceAccountRecord, AccountRefreshTrigger) async throws -> ServiceAccountDisplay = ServiceAccounts.fetch) {
        self.storage = storage
        self.defaults = defaults
        self.distributes = distributes
        self.fetchAccount = fetchAccount
        enabled = defaults.bool(forKey: MultipleAccountAccess.preferenceKey)
        observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.enabled { await self.syncCloud() }
            }
        }
        if enabled { load() }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func load() {
        guard !loaded else { return }
        do {
            if let text = try ProviderCredentialStore.read(kind: .serviceAccounts, service: storage) {
                records = try JSONDecoder().decode([ServiceAccountRecord].self, from: Data(text.utf8))
            }
            loaded = true
            error = nil
        } catch { self.error = "无法读取本机账号，请解锁设备后重试。" }
    }

    enum Failure: Error { case unavailable, invalid }
    func save(_ next: [ServiceAccountRecord]) throws {
        guard loaded else { throw Failure.unavailable }
        let data = try JSONEncoder().encode(next)
        try ProviderCredentialStore.save(String(decoding: data, as: UTF8.self), kind: .serviceAccounts, service: storage)
        records = next
    }

    func setEnabled(_ value: Bool, hasPro: Bool) {
        guard !value || MultipleAccountAccess.allows(hasPro: hasPro) else { return }
        if value { load(); guard loaded else { return } }
        epoch = UUID()
        enabled = value
        defaults.set(value, forKey: MultipleAccountAccess.preferenceKey)
        changed()
        if value && distributes { Task { await refreshAll(.automatic) } }
    }

    func append(_ record: ServiceAccountRecord) throws {
        guard enabled, !record.display.name.isEmpty, record.display.name.count <= 64, !records.contains(where: { $0.id == record.id }) else { throw Failure.invalid }
        try save(records + [record])
        changed()
    }

    func remove(_ id: UUID) throws {
        try save(records.filter { $0.id != id })
        changed()
    }

    func rename(_ id: UUID, to name: String) throws {
        guard let index = records.firstIndex(where: { $0.id == id }), !name.isEmpty, name.count <= 64 else { throw Failure.invalid }
        var next = records
        next[index].display.name = name
        try save(next)
        changed()
    }

    func refreshAll(_ trigger: AccountRefreshTrigger) async {
        guard enabled else {
            if defaults.bool(forKey: "serviceAccounts.cloudPending") { await syncCloud() }
            return
        }
        load()
        guard loaded else { return }
        async let cloud: Void = syncCloud()
        await withTaskGroup(of: Void.self) { group in
            for record in records { group.addTask { await self.refresh(record.id, trigger: trigger) } }
        }
        await cloud
    }

    func refresh(_ id: UUID, trigger: AccountRefreshTrigger = .manual) async {
        guard enabled, let index = records.firstIndex(where: { $0.id == id }), busy.insert(id).inserted else { return }
        defer { busy.remove(id) }
        let record = records[index]
        guard Date().timeIntervalSince(record.lastAttempt ?? .distantPast) >= trigger.minimumInterval else { return }
        let generation = epoch
        var next = records
        next[index].lastAttempt = Date()
        do { try save(next) } catch { self.error = "无法保存账号。"; return }
        var display = record.display
        do { display = try await fetchAccount(record, trigger) }
        catch { display.markStale() }
        guard generation == epoch, enabled, let current = records.firstIndex(where: { $0.id == id }) else { return }
        next = records
        display.name = next[current].display.name
        next[current].display = display
        do { try save(next); changed() } catch { self.error = "无法保存账号。" }
    }

    private func changed() {
        guard distributes else { return }
        let revision = max(Date().timeIntervalSince1970, defaults.double(forKey: "serviceAccounts.revision") + 0.001)
        defaults.set(revision, forKey: "serviceAccounts.revision")
        if defaults.string(forKey: "serviceAccounts.owner") != nil {
            defaults.set(true, forKey: "serviceAccounts.cloudPending")
            Task { await syncCloud() }
        }
    }

    var cloudEnabled: Bool { syncOwner != nil && !defaults.bool(forKey: "serviceAccounts.disconnecting") }
    func disconnectCloud() {
        defaults.set(true, forKey: "serviceAccounts.disconnecting")
        objectWillChange.send()
        changed()
    }

    var syncOwner: String? { defaults.string(forKey: "serviceAccounts.owner") }
    func connectCloud() async {
        do {
            let id = try await ServiceAccountCloud().accountID()
            guard enabled else { return }
            defaults.set(false, forKey: "serviceAccounts.disconnecting")
            defaults.set(id, forKey: "serviceAccounts.owner")
            objectWillChange.send()
            changed()
        } catch { self.error = "无法连接 iCloud。" }
    }

    func syncCloud() async {
        guard distributes else { return }
        guard let bound = syncOwner, defaults.bool(forKey: "serviceAccounts.cloudPending"), loaded || !enabled else { return }
        let revision = defaults.double(forKey: "serviceAccounts.revision")
        do {
            let toolIDs = Set(PlanProviderKind.allCases.map { $0.toolKind.rawValue })
            let rows = enabled && cloudEnabled ? records.map(\.display).filter { toolIDs.contains($0.provider) } : []
            try await ServiceAccountCloud().save(.init(revision: Date(timeIntervalSince1970: revision), accounts: rows), accountID: bound)
            if defaults.double(forKey: "serviceAccounts.revision") == revision {
                defaults.set(false, forKey: "serviceAccounts.cloudPending")
                if defaults.bool(forKey: "serviceAccounts.disconnecting") {
                    defaults.removeObject(forKey: "serviceAccounts.owner")
                    defaults.removeObject(forKey: "serviceAccounts.disconnecting")
                }
                error = nil
            }
        } catch { self.error = "多账号 iCloud 同步未完成。" }
    }
}


enum AccountRefreshTrigger {
    case manual, automatic, verification
    var minimumInterval: TimeInterval { self == .automatic ? 300 : 60 }
}
