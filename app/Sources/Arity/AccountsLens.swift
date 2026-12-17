import ArityCore
import Foundation

extension UiProviderConfig: Identifiable {
    public var id: String { name }
    var builtin: Bool {
        ["mlx", "openai", "openai-chat", "codex", "nous", "opencode", "opencode-go"].contains(name)
    }
}

enum PlanKind {
    case subscription
    case apiKey
}

/// One credential at one endpoint inside an account, possibly reached over several wire providers.
struct AccountPlan: Identifiable, Equatable {
    let id: String
    let title: String
    let providers: [UiProviderConfig]

    var ready: Bool { providers.contains(where: \.ready) }
    var oauth: Bool { providers.contains { $0.name == "codex" } }
    var local: Bool { providers.contains(where: \.local) }
    var keyed: Bool { providers.contains(where: \.needsKey) }

    var kind: PlanKind? {
        if oauth || (providers.first?.account == "OpenCode" && title == "OpenCode Go") {
            return .subscription
        }
        return keyed ? .apiKey : nil
    }

    var openAITitle: String {
        oauth ? "ChatGPT" : title.replacingOccurrences(of: "OpenAI API key", with: "OpenAI API", options: .anchored)
    }

    var accessTitle: String {
        if local { return "Local inference" }
        if oauth { return "ChatGPT" }
        if !providers.contains(where: \.builtin), let provider = providers.first,
           Account.builtin.contains(provider.account) {
            let label = title.hasPrefix("OpenCode ") ? String(title.dropFirst("OpenCode ".count)) : "API"
            return "\(label) · \(provider.name)"
        }
        if title.hasPrefix("OpenAI API key") { return String(openAITitle.dropFirst("OpenAI ".count)) }
        if title.hasPrefix("OpenCode ") { return String(title.dropFirst("OpenCode ".count)) }
        return keyed ? "API key" : "Endpoint"
    }

    var keyName: String? { providers.first(where: \.needsKey)?.keyName }

    func setupTitle(among choices: [AccountPlan]) -> String {
        guard let kind else { return accessTitle }
        let label = kind == .subscription ? "Subscription" : "API"
        guard choices.contains(where: { $0.id != id && $0.kind == kind }) else { return label }
        return "\(label) · \(providers.first?.name ?? title)"
    }
}

struct Account: Identifiable, Equatable {
    static let builtin = ["OpenAI", "This Mac", "OpenCode", "Nous"]

    static func displayName(for id: String) -> String {
        id == "This Mac" ? "Local server" : id
    }

    var displayName: String { Self.displayName(for: id) }

    let id: String
    let plans: [AccountPlan]

    var connected: Bool { plans.contains(where: \.ready) }
    var custom: Bool { !Self.builtin.contains(id) }
    var displayPlans: [AccountPlan] {
        id == "OpenAI" ? OpenAISection.allCases.flatMap { plans(in: $0) } : plans
    }
    /// Keys the account's plans share; OpenCode's Zen and Go plans use one key.
    var keyNames: [String] {
        var seen = Set<String>()
        return plans.flatMap(\.providers).filter(\.needsKey).map(\.keyName).filter { seen.insert($0).inserted }
    }

    func keyLabel(_ key: String) -> String {
        return keyNames.count > 1 ? key : "API key"
    }

    func plans(in section: OpenAISection) -> [AccountPlan] {
        guard id == "OpenAI" else { return [] }
        return plans.filter { $0.oauth == (section == .chatGPT) }
    }
}

enum OpenAISection: String, CaseIterable {
    case api = "API"
    case chatGPT = "ChatGPT"
}

/// Where an account stands for one model: its place among enabled routes, opted out, or absent.
enum AccountRank: Equatable {
    case rank(Int)
    case off
    case absent
}

extension AppStore {
    var configuredAccounts: [Account] {
        let reported = Set(rateLimits.map(\.provider))
        let configured = Set(allowanceSettings.filter { !$0.value.isEmpty }.map(\.account))
        return accounts.compactMap { account in
            let visible = account.displayPlans.filter { plan in
                if account.custom || configured.contains(plan.id) || seenReadyPlans.contains(plan.id) {
                    return true
                }
                return plan.providers.contains { provider in
                    reported.contains(provider.name) || !provider.builtin
                        || (provider.name == "mlx" && provider.url != "http://127.0.0.1:8080/v1")
                }
            }
            return visible.isEmpty ? nil : Account(id: account.id, plans: visible)
        }
    }

    func coveredModels(for plan: AccountPlan, excludingPools pools: Set<String> = []) -> [UiModelRoutes] {
        let listed = Set(pools.flatMap { models(inPool: $0, planId: plan.id) })
        return routeCatalog.filter { model in
            !listed.contains(model.modelId) && model.routes.contains { $0.planId == plan.id }
        }
    }

    func models(inPool pool: String, planId: String) -> [String] {
        let eligible = routeCatalog.compactMap { model in
            model.routes.contains { $0.planId == planId && $0.complimentaryPool == pool } ? model.modelId : nil
        }
        guard let order = poolDisplayOrders.first(where: { $0.planId == planId && $0.pool == pool }) else {
            return eligible
        }
        let available = Set(eligible)
        let saved = Set(order.models)
        return order.models.filter(available.contains) + eligible.filter { !saved.contains($0) }
    }

    func savePoolOrder(_ models: [String], pool: String, planId: String) {
        let current = self.models(inPool: pool, planId: planId)
        guard let client, current != models, current.count == models.count, Set(current) == Set(models) else { return }
        let order = PoolDisplayOrder(planId: planId, pool: pool, models: models)
        do {
            try client.setPoolDisplayOrder(order: order, requestId: UUID().uuidString)
            poolDisplayOrders = try client.poolDisplayOrders()
            routeSaveError = nil
        } catch { routeSaveError = error.localizedDescription }
    }

    func planKind(for route: UiPlanRoute) -> PlanKind? {
        accounts.first { $0.id == route.account }?.plans.first { $0.id == route.planId }?.kind
    }

    var accounts: [Account] {
        var names: [String] = []
        var plans: [String: [AccountPlan]] = [:]
        for provider in providers {
            if plans[provider.account] == nil { names.append(provider.account) }
            var list = plans[provider.account, default: []]
            if let i = list.firstIndex(where: { $0.id == provider.planId }) {
                list[i] = AccountPlan(id: list[i].id, title: list[i].title, providers: list[i].providers + [provider])
            } else {
                list.append(AccountPlan(id: provider.planId, title: provider.planTitle, providers: [provider]))
            }
            plans[provider.account] = list
        }
        let order = { (name: String) in Account.builtin.firstIndex(of: name) ?? Account.builtin.count }
        return names
            .sorted { (order($0), $0) < (order($1), $1) }
            .map { Account(id: $0, plans: plans[$0] ?? []) }
    }

    func rank(of account: String, for model: String) -> AccountRank {
        let routes = routes(for: model)
        guard let index = routes.firstIndex(where: { $0.account == account }) else { return .absent }
        guard routes[index].enabled else { return .off }
        return .rank(routes[..<index].filter(\.enabled).count + 1)
    }

    /// Models in catalog (benchmark) order, split into those a new chat can use now and the rest.
    func modelSections(account: String?, query: String) -> (ready: [UiModelRoutes], unavailable: [UiModelRoutes]) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = routeCatalog.filter { entry in
            (account == nil || entry.routes.contains { $0.account == account })
                && (needle.isEmpty || entry.modelId.localizedCaseInsensitiveContains(needle))
        }
        return (shown.filter { $0.preferredSpec != nil }, shown.filter { $0.preferredSpec == nil })
    }

    /// Why a route cannot send: a ChatGPT sign-in, a missing key, or a local server not answering.
    func blocker(_ route: UiPlanRoute) -> String {
        if route.oauth { return "Sign in needed" }
        let keyed = route.endpoints.compactMap { wire in providers.first { $0.name == wire.provider } }
        if keyed.contains(where: { $0.needsKey && !hasKey($0.keyName) }) { return "Key needed" }
        return route.endpoints.contains(where: \.local) ? "Not reachable" : "Key needed"
    }

    func unavailableReason(_ entry: UiModelRoutes) -> String {
        guard let route = entry.routes.first(where: \.enabled) else {
            return entry.routes.isEmpty ? "No routes" : "All routes off"
        }
        let reason = blocker(route)
        return reason == "Not reachable" ? "\(Account.displayName(for: route.account)) not reachable" : reason
    }

    /// "ChatGPT", "ChatGPT → OpenAI API key", or "ChatGPT +2" for the enabled routes in order.
    func routeSummary(_ entry: UiModelRoutes) -> String {
        let titles = entry.routes.filter(\.enabled).map(\.displayTitle)
        switch titles.count {
        case 0: return "Off"
        case 1: return titles[0]
        case 2: return titles.joined(separator: " → ")
        default: return "\(titles[0]) +\(titles.count - 1)"
        }
    }

    /// A plan's usage windows across every model it serves. Plan windows and daily pools are
    /// shared, so each shows once with its newest report; other limits are per model and say so.
    func meters(forPlan planId: String) -> [UiMeter] {
        var latest: [String: UiMeter] = [:]
        for route in routeCatalog.lazy.flatMap(\.routes) where route.planId == planId {
            for var meter in route.meters {
                if !meter.id.hasPrefix("plan:") && !meter.id.hasPrefix("daily:") {
                    meter.id = "\(route.modelId)/\(meter.id)"
                    meter.label = "\(route.modelId) · \(meter.label)"
                }
                if let seen = latest[meter.id], (seen.observedMs ?? 0) >= (meter.observedMs ?? 0) { continue }
                latest[meter.id] = meter
            }
        }
        return latest.values.sorted { $0.id < $1.id }
    }

    /// Distinct ready models an account can send to now.
    func readyModelCount(_ account: Account) -> Int {
        Set(routeCatalog.filter { $0.routes.contains { $0.account == account.id && $0.ready } }.map(\.modelId)).count
    }

    func allowanceValue(planId: String, scope: String) -> String {
        allowanceSettings.first { $0.account == planId && $0.scope == scope }?.value ?? ""
    }

    func setAllowance(planId: String, scope: String, value: String) {
        guard let client else { return }
        do {
            try client.setAllowance(setting: AllowanceSetting(account: planId, scope: scope, value: value),
                                    requestId: UUID().uuidString)
            reloadRoutes()
            routeSaveError = nil
        } catch { routeSaveError = error.localizedDescription }
    }
}
