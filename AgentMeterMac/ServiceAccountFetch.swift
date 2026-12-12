import AgentMeterCore
import Foundation

extension ServiceAccounts {
    static var providers: [String] {
        PlanProviderKind.allCases.map { $0.toolKind.rawValue } + ManualProviderKind.allCases.filter { $0.category == .billing }.map(\.rawValue)
    }

    static func fetch(_ record: ServiceAccountRecord, trigger: AccountRefreshTrigger) async throws -> ServiceAccountDisplay {
        var display = record.display
        let provider = display.provider
        let key = record.key
        let extra = record.secondary
        if let service = ManualProviderKind(rawValue: provider), service.category == .billing {
            let value: AccountBillingValue
            switch service {
            case .kimiAPI: value = .kimiAPI(try await KimiAPIBalanceAdapter(region: record.region).fetch(apiKey: key))
            case .deepSeek: value = .deepSeek(try await DeepSeekBalanceAdapter().fetch(apiKey: key))
            case .openRouter: value = .openRouter(try await OpenRouterUsageAdapter().fetch(apiKey: key))
            case .xAI: value = .xAI(try await GrokAPIUsageAdapter().fetch(credentials: .init(managementKey: key, teamID: extra)))
            case .openAIAPI: value = .openAIAPI(try await OpenAIAPICostAdapter().fetch(adminKey: key))
            case .anthropicAPI: value = .anthropicAPI(try await AnthropicAPICostAdapter().fetch(adminKey: key))
            default: throw Failure.invalid
            }
            display.applyBilling(value)
            return display
        }

        let snapshot: QuotaSnapshot
        switch provider {
        case "kimiCode": snapshot = try await KimiCodeAdapter().fetch(accessToken: key)
        case "glmCoding": snapshot = try await GLMCodingPlanAdapter(region: record.region).fetch(apiKey: key)
        case "miniMax": snapshot = try await MiniMaxTokenPlanAdapter(region: record.region).fetch(apiKey: key)
        case "arkCoding", "arkAgent":
            snapshot = try await ArkPlanAdapter(product: provider == "arkCoding" ? .coding : .agent)
                .fetch(credentials: ArkPlanCredentials(accessKeyID: extra, secretAccessKey: key))
        case "claudeCode": snapshot = try await ClaudeCodeAdapter().fetch(accessToken: key)
        case "codex": snapshot = try await CodexPlanAdapter().fetch(accessToken: key, accountID: extra.isEmpty ? nil : extra)
        case "cursor": snapshot = try await CursorPlanAdapter().fetch(accessToken: key)
        case "copilot": snapshot = try await CopilotUsageAdapter().fetch(token: key)
        case "zed": snapshot = try await ZedUsageAdapter().fetch(credentials: .init(userID: extra, accessToken: key, serverURL: URL(string: "https://zed.dev")!))
        case "jetBrainsAI", "windsurf", "antigravity", "gemini":
            guard extra.hasPrefix("/") else { throw Failure.invalid }
            let home = URL(fileURLWithPath: extra, isDirectory: true)
            switch provider {
            case "jetBrainsAI": snapshot = try JetBrainsAILocalAdapter().fetch(home: home)
            case "windsurf": snapshot = try WindsurfLocalAdapter().fetch(home: home)
            case "gemini":
                let adapter = GeminiCLIAdapter()
                snapshot = try await adapter.fetch(credentials: adapter.resolveCredentials(home: home))
            default:
                // The chosen profile provides data only. Run the installed CLI, never an executable from that profile.
                let installed = MacAntigravityCLI()
                let binaries = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path] + installed.systemPaths
                var cli = MacAntigravityCLI()
                cli.home = home
                cli.systemPaths = binaries
                cli.isExecutable = { binaries.contains($0.path) && FileManager.default.isExecutableFile(atPath: $0.path) }
                snapshot = try await cli.fetch().snapshot
            }
        default: throw Failure.invalid
        }
        display.apply(snapshot)
        return display
    }
}

private extension ServiceAccountDisplay {
    mutating func applyBilling(_ value: AccountBillingValue) {
        typealias Amount = ServiceAccountDisplay.Amount
        func amount(_ label: String, _ value: Decimal, _ currency: String = "USD") -> Amount {
            Amount(label, NSDecimalNumber(decimal: value).stringValue, currency)
        }
        func costs(_ daily: Decimal, _ weekly: Decimal, _ monthly: Decimal) -> [Amount] {
            [amount("今日消费", daily), amount("本周消费", weekly), amount("本月消费", monthly)]
        }
        let result: (DataConfidence, Date, [Amount])
        switch value {
        case .deepSeek(let v):
            result = (v.confidence, v.updatedAt, [.init("总余额", v.totalBalance, v.currency), .init("赠金", v.grantedBalance, v.currency), .init("充值余额", v.toppedUpBalance, v.currency)])
        case .kimiAPI(let v):
            let currency = v.region == .china ? "CNY" : "USD"
            result = (v.confidence, v.updatedAt, [amount("可用余额", v.availableBalance, currency), amount("赠金", v.voucherBalance, currency), amount("充值余额", v.cashBalance, currency)])
        case .openRouter(let v):
            var rows = costs(v.usageDaily, v.usageWeekly, v.usageMonthly)
            if let remaining = v.limitRemaining { rows.append(amount("剩余额度", remaining)) }
            if let limit = v.limit { rows.append(amount("上限", limit)) }
            result = (v.confidence, v.updatedAt, rows)
        case .xAI(let v):
            result = (v.confidence, v.updatedAt, costs(v.usageDaily, v.usageWeekly, v.usageMonthly)
                + [amount("预付余额", v.prepaidBalance), amount("月度后付限额", v.postpaidMonthlyLimit)])
        case .openAIAPI(let v), .anthropicAPI(let v):
            result = (v.confidence, v.updatedAt, costs(v.usageDaily, v.usageWeekly, v.usageMonthly))
        }
        guard result.0 != .unknown else { markStale(); return }
        (confidence, updatedAt, amounts) = result
    }
}


private enum AccountBillingValue {
    case deepSeek(DeepSeekBalance), openRouter(OpenRouterUsage), xAI(GrokAPIUsage), kimiAPI(KimiAPIBalance)
    case openAIAPI(APICostUsage), anthropicAPI(APICostUsage)
}
