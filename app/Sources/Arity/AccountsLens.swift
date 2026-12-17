import ArityCore
import Foundation

extension UiProviderConfig: Identifiable {
    public var id: String { name }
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
}

struct Account: Identifiable, Equatable {
    static let builtin = ["OpenAI", "This Mac", "OpenCode", "Nous"]

    let id: String
    let plans: [AccountPlan]

    var connected: Bool { plans.contains(where: \.ready) }
    var custom: Bool { !Self.builtin.contains(id) }
    /// Keys the account's plans share; OpenCode's Zen and Go plans use one key.
    var keyNames: [String] {
        var seen = Set<String>()
        return plans.flatMap(\.providers).filter(\.needsKey).map(\.keyName).filter { seen.insert($0).inserted }
    }

    func keyLabel(_ key: String) -> String {
        return keyNames.count > 1 ? key : "API key"
    }
}

enum ProviderDestination: Identifiable {
    case account(Account)
    case openAI(AccountPlan)

    var id: String {
        switch self {
        case .account(let account): "account:\(account.id)"
        case .openAI(let plan): "plan:\(plan.id)"
        }
    }

    var title: String {
        switch self {
        case .account(let account): account.id
        case .openAI(let plan):
            plan.oauth ? "ChatGPT" : plan.title.replacingOccurrences(of: "OpenAI API key", with: "OpenAI API", options: .anchored)
        }
    }
}

/// Where an account stands for one model: its place among enabled routes, opted out, or absent.
enum AccountRank: Equatable {
    case rank(Int)
    case off
    case absent
}

extension AppStore {
    var providerDestinations: [ProviderDestination] {
        accounts.flatMap { account -> [ProviderDestination] in
            guard account.id == "OpenAI" else { return [.account(account)] }
            let ordered = account.plans.filter(\.oauth) + account.plans.filter { !$0.oauth }
            return ordered.map(ProviderDestination.openAI)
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
        return reason == "Not reachable" ? "\(route.account) not reachable" : reason
    }

    /// "ChatGPT", "ChatGPT → OpenAI API key", or "ChatGPT +2" for the enabled routes in order.
    func routeSummary(_ entry: UiModelRoutes) -> String {
        let titles = entry.routes.filter(\.enabled).map(\.title)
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
