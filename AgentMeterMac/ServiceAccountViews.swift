import AgentMeterCore
import SwiftUI

struct ServiceAccountSettings: View {
    @ObservedObject private var accounts = ServiceAccounts.shared
    @State private var adding = false
    @State private var removing: ServiceAccountRecord?
    @State private var editing: ServiceAccountRecord?
    @State private var newName = ""
    let hasPro: Bool

    var body: some View {
        Section {
            Toggle("多账号", isOn: Binding(get: { accounts.enabled }, set: { accounts.setEnabled($0, hasPro: hasPro) }))
            if accounts.enabled {
                ForEach(accounts.records) { row in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.display.name)
                            Text(row.display.providerName).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Menu {
                            Button("重命名") { newName = row.display.name; editing = row }
                            Button("删除账号", role: .destructive) { removing = row }
                        } label: { Image(systemName: "ellipsis.circle") }
                    }
                }
                Button { adding = true } label: { Label("添加账号", systemImage: "person.badge.plus") }
                Toggle("同步套餐账号到 iCloud", isOn: Binding(get: { accounts.cloudEnabled }, set: { value in
                    if value { Task { await accounts.connectCloud() } } else { accounts.disconnectCloud() }
                }))
                Text("使用一台 Mac 发布套餐额度。同一 Apple ID 的 iPhone 开启多账号后可查看。").font(.caption)
            }
            if let error = accounts.error { Text(L10n.string(error)).font(.caption).foregroundStyle(.secondary) }
        } footer: {
            Text("为同一服务添加工作、个人等账号，分别查看额度。关闭后保留已添加的账号并暂停刷新。")
        }
        .sheet(isPresented: $adding) { ServiceAccountEditor() }
        .alert("重命名", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("账号名称", text: $newName)
            Button("保存") {
                guard let editing else { return }
                do { try accounts.rename(editing.id, to: newName.trimmingCharacters(in: .whitespacesAndNewlines)) }
                catch { accounts.error = "无法保存账号。" }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除此账号及其本地凭据？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { row in
            Button("删除账号", role: .destructive) {
                do { try accounts.remove(row.id) } catch { accounts.error = "无法保存账号。" }
            }
        }
    }
}


private struct ServiceAccountEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var provider = "codex"
    @State private var name = ""
    @State private var key = ""
    @State private var secondary = ""
    @State private var region = ProviderRegion.global
    @State private var preview: ServiceAccountRecord?
    @State private var busy = false
    @State private var error: String?
    @State private var id = UUID()
    @State private var request: Task<Void, Never>?
    private var profile: Bool { ["jetBrainsAI", "windsurf", "antigravity", "gemini"].contains(provider) }
    private var secondaryLabel: String? {
        if profile { return "账号配置根目录" }
        switch provider {
        case "arkCoding", "arkAgent": return "Access Key ID"
        case "xAI": return "Team ID"
        case "zed": return "User ID"
        case "codex": return "Account ID（可选）"
        default: return nil
        }
    }
    private var keyLabel: String {
        switch provider {
        case "claudeCode", "codex", "copilot", "cursor", "zed": "Access Token"
        case "arkCoding", "arkAgent": "Secret Access Key"
        case "openAIAPI", "anthropicAPI": "Admin API Key"
        case "xAI": "Management Key"
        default: "API Key"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("添加账号").font(.title2.bold())
            if let preview {
                ServiceAccountFacts(account: preview.display)
                HStack {
                    Button("返回") { self.preview = nil }
                    Button("确认添加") { commit(preview) }.buttonStyle(.borderedProminent)
                }
            } else {
                Form {
                    Picker("服务商", selection: $provider) {
                        ForEach(ServiceAccounts.providers, id: \.self) { id in
                            Text(ServiceAccountDisplay(name: "", provider: id, device: .mac).providerName).tag(id)
                        }
                    }
                    TextField("账号名称", text: $name)
                    Group {
                        if let secondaryLabel { TextField(L10n.string(secondaryLabel), text: $secondary) }
                        if !profile { SecureField(keyLabel, text: $key) }
                        if ["miniMax", "kimiAPI", "glmCoding"].contains(provider) {
                            Picker("区域", selection: $region) { Text("国际").tag(ProviderRegion.global); Text("中国大陆").tag(ProviderRegion.china) }
                        }
                    }
                }
                .disabled(busy)
                .onChange(of: provider) { _ in key = ""; secondary = ""; error = nil }
                Button(L10n.string("验证账号")) { verify() }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || cleanName.isEmpty || cleanName.count > 64 || (!profile && key.isEmpty)
                        || (secondaryLabel != nil && provider != "codex" && secondary.isEmpty))
            }
            if busy { ProgressView() }
            if let error { Text(L10n.string(error)).font(.footnote).foregroundStyle(.secondary) }
            Button("取消", role: .cancel) { dismiss() }
        }
        .padding()
        .frame(minWidth: 400, idealHeight: 360)
        .onDisappear { request?.cancel() }
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func verify() {
        let device = QuotaCollectorDevice.mac
        var row = ServiceAccountRecord(display: .init(id: id, name: cleanName, provider: provider, device: device))
        row.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        row.secondary = secondary.trimmingCharacters(in: .whitespacesAndNewlines)
        row.region = region
        error = nil; busy = true
        request = Task {
            defer { busy = false }
            do {
                row.display = try await ServiceAccounts.fetch(row, trigger: .verification)
                try Task.checkCancellation()
                guard row.display.confidence == .fresh else { throw ServiceAccounts.Failure.invalid }
                row.lastAttempt = Date()
                preview = row
            } catch { self.error = "验证失败，请检查账号凭据或稍后重试。" }
        }
    }
    private func commit(_ row: ServiceAccountRecord) {
        do { try ServiceAccounts.shared.append(row); dismiss() }
        catch { self.error = "无法保存账号。" }
    }
}

struct ServiceAccountRows: View {
    @ObservedObject private var accounts = ServiceAccounts.shared
    var body: some View {
        if !accounts.displays.isEmpty {
            VStack(spacing: 0) {
                ForEach(accounts.displays) { row in
                    Divider().overlay(Color.menuSeparator)
                    HStack(alignment: .top, spacing: 8) {
                        ServiceAccountFacts(account: row)
                        if accounts.busy.contains(row.id) {
                            ProgressView()
                                .controlSize(.small)
                                .padding(.top, 2)
                        } else {
                            Button {
                                Task {
                                    await accounts.refresh(row.id)
                                }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Color.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.string("刷新额度"))
                            .accessibilityLabel(L10n.string("刷新额度"))
                        }
                    }
                    .padding(.init(top: 10, leading: 16, bottom: 12, trailing: 16))
                }
            }
        }
    }
}
