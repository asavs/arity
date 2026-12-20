import ArityCore
import Foundation
import Testing
@testable import Arity

@MainActor
@Test func typeToSearchLeavesShortcutsAndNavigationAlone() {
    #expect(CatalogSearch.startsSearch("g", modifiers: []))
    #expect(CatalogSearch.startsSearch("G", modifiers: [.shift]))
    #expect(CatalogSearch.startsSearch("4", modifiers: [.numericPad]))
    #expect(CatalogSearch.startsSearch("模", modifiers: []))
    #expect(CatalogSearch.startsSearch("", modifiers: [.option]))
    #expect(!CatalogSearch.startsSearch("f", modifiers: [.command]))
    #expect(!CatalogSearch.startsSearch("p", modifiers: [.control]))
    #expect(!CatalogSearch.startsSearch("\u{F701}", modifiers: [.function]))
    for key in ["", " ", "\r", "\t", "\u{1b}", "\u{7f}", "\u{F702}"] {
        #expect(!CatalogSearch.startsSearch(key, modifiers: []))
    }
}

@MainActor
@Test func configuredPlansDoNotFilterCatalogOrDuplicateWires() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    store.providers = try client.listProviders()
    store.reloadRoutes()
    let catalog = store.routeCatalog.map(\.modelId)
    #expect(store.configuredAccounts.isEmpty)
    #expect(store.accounts.count == 4)
    try client.setKey(keyName: "openai", key: "fixture")
    store.providers = try client.listProviders()
    store.reloadRoutes()
    let plans = store.configuredAccounts.flatMap(\.plans)
    #expect(plans.map(\.accessTitle) == ["API"])
    let api = try #require(plans.first)
    #expect(api.providers.count == 2)
    #expect(store.coveredModels(for: api).map(\.modelId).filter { $0 == "gpt-4.1" }.count == 1)
    #expect(!store.coveredModels(for: api).contains { $0.modelId == "gpt-6.1-terra" })
    #expect(store.routeCatalog.map(\.modelId) == catalog)
}

@MainActor
@Test func removedBuiltinKeyStaysRepairableForTheSession() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    #expect(await store.setKey(keyName: "openai", key: "fixture"))
    let plan = try #require(store.configuredAccounts.first?.plans.first)
    #expect(plan.ready)
    #expect(await store.setKey(keyName: "openai", key: ""))
    let repair = try #require(store.configuredAccounts.first?.plans.first)
    #expect(repair.id == plan.id)
    #expect(!repair.ready)
    #expect(repair.keyName == "openai")
}

@MainActor
@Test func missingCredentialsAndLostLocalProbeKeepRepairablePlansVisible() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.upsertProvider(name: "work", url: "https://api.openai.com/v1", wire: "responses",
                              needsKey: true, keyName: "work", sessionHeader: nil, models: ["gpt-4.1"])
    store.providers = try client.listProviders()
    let local = try #require(store.providers.firstIndex { $0.name == "mlx" })
    store.providers[local].ready = true
    store.providers[local].ready = false
    store.rateLimits = [UiRateLimit(modelId: nil, provider: "codex", limitName: "weekly",
                                    limitVal: 100, remaining: 20, resetSecs: nil, observedMs: 1)]
    let plans = store.configuredAccounts.flatMap(\.plans)
    #expect(plans.count == 3)
    #expect(plans.allSatisfy { !$0.ready })
    #expect(plans.contains { $0.local })
    #expect(plans.contains { $0.oauth })
    #expect(plans.contains { $0.keyName == "work" })
}

@MainActor
@Test func providerDestinationsSeparateOpenAIPlansAndKeepSharedAccounts() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.setKey(keyName: "openai", key: "fixture")
    try client.upsertProvider(name: "work", url: "https://api.openai.com/v1", wire: "responses",
                              needsKey: true, keyName: "work", sessionHeader: nil, models: ["gpt-4.1"])
    store.providers = try client.listProviders()
    let destinations = store.accounts
    #expect(destinations.filter { $0.id == "OpenAI" }.count == 1)
    #expect(Set(destinations.map(\.id)).count == destinations.count)
    let openAI = try #require(destinations.first { $0.id == "OpenAI" })
    let openCode = try #require(destinations.first { $0.id == "OpenCode" })
    #expect(openAI.plans(in: .chatGPT).map(\.openAITitle) == ["ChatGPT"])
    #expect(openAI.plans(in: .api).count == 2)
    #expect(Set(openAI.plans.map(\.id)).count == 3)
    let chat = try #require(openAI.plans(in: .chatGPT).first)
    let api = try #require(openAI.plans(in: .api).first { $0.openAITitle == "OpenAI API" })
    let work = try #require(openAI.plans(in: .api).first { $0.openAITitle == "OpenAI API · work" })
    #expect(chat.oauth && !chat.ready && !chat.keyed)
    #expect(api.keyed && api.ready && !api.oauth && api.providers.count == 2)
    #expect(!work.ready && work.id != api.id)
    #expect(openCode.plans.count == 2 && openCode.keyNames == ["opencode"])
    #expect(store.routeCatalog.first { $0.modelId == "gpt-4.1" }?.maker == "OpenAI")
}

@MainActor
@Test func planIconsDistinguishSubscriptionFromKeyAuthentication() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.upsertProvider(name: "go-alias", url: "https://opencode.ai/inference/go/openai/v1/",
                              wire: "chat_completions", needsKey: true, keyName: "opencode",
                              sessionHeader: "x-opencode-session", models: ["gpt-4.1"])
    try client.upsertProvider(name: "OpenCode Go", url: "https://work.invalid/v1",
                              wire: "responses", needsKey: true, keyName: "work",
                              sessionHeader: nil, models: ["gpt-4.1"])
    store.providers = try client.listProviders()
    store.reloadRoutes()
    let openCode = try #require(store.accounts.first { $0.id == "OpenCode" })
    #expect(openCode.plans.allSatisfy { $0.keyed })
    #expect(openCode.plans.first { $0.title == "OpenCode Zen" }?.kind == .apiKey)
    #expect(openCode.plans.first { $0.title == "OpenCode Go" }?.kind == .subscription)
    let openAI = try #require(store.accounts.first { $0.id == "OpenAI" })
    #expect(openAI.plans.first { $0.oauth }?.kind == .subscription)
    #expect(openAI.plans.first { $0.keyed }?.kind == .apiKey)
    let local = try #require(store.accounts.first { $0.id == "This Mac" }?.plans.first)
    #expect(local.kind == nil)
    let routes = store.routes(for: "gpt-4.1")
    let go = try #require(routes.first { $0.account == "OpenCode" })
    let custom = try #require(routes.first { $0.account == "OpenCode Go" })
    #expect(store.planKind(for: go) == .subscription)
    #expect(store.planKind(for: custom) == .apiKey)
}

@MainActor
@Test func planTilesAndCoverageRespectAccessKindAndDisplayedPools() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    store.providers = try client.listProviders()
    let openAI = try #require(store.accounts.first { $0.id == "OpenAI" })
    let api = try #require(openAI.plans.first { $0.keyed })
    let chat = try #require(openAI.plans.first { $0.oauth })
    #expect(api.setupTitle(among: openAI.plans) == "API")
    #expect(chat.setupTitle(among: openAI.plans) == "Subscription")
    let openCode = try #require(store.accounts.first { $0.id == "OpenCode" })
    #expect(Set(openCode.plans.map { $0.setupTitle(among: openCode.plans) }) == ["API", "Subscription"])
    store.setAllowance(planId: api.id, scope: "daily-tier", value: "lower")
    let pools = Set(store.meters(forPlan: api.id).compactMap(\.dailyPool))
    #expect(store.coveredModels(for: api).count == 3)
    #expect(store.coveredModels(for: api, excludingPools: pools).isEmpty)
    #expect(store.coveredModels(for: api, excludingPools: ["small"]).map(\.modelId) == ["gpt-4.1"])
    #expect(store.coveredModels(for: chat).count == 2)
}

@MainActor
@Test func poolDisplayOrderSurvivesRelaunchWithoutChangingRoutesOrEligibility() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    store.providers = try client.listProviders()
    let api = try #require(store.providers.first { $0.name == "openai" })
    let plan = api.planId
    store.setAllowance(planId: plan, scope: "daily-tier", value: "lower")
    let small = store.models(inPool: "small", planId: plan)
    let standard = store.models(inPool: "standard", planId: plan)
    #expect(small == ["o4-mini", "gpt-4.1-mini"])
    #expect(standard == ["gpt-4.1"])
    let routes = store.routeCatalog
    let reordered = Array(small.reversed())
    store.savePoolOrder(reordered, pool: "small", planId: plan)
    store.savePoolOrder(standard, pool: "small", planId: plan)
    #expect(try client.replayCheck().ok)
    let reopened = AppStore(dataDirectory: home.path)
    #expect(reopened.routeCatalog == routes)
    #expect(reopened.models(inPool: "small", planId: plan) == reordered)
    #expect(reopened.models(inPool: "standard", planId: plan) == standard)
    #expect(try client.routePreferences().isEmpty)
    try client.upsertProvider(name: "pool-extra", url: api.url, wire: api.wire, needsKey: true,
                              keyName: api.keyName, sessionHeader: nil, models: ["gpt-5-mini", "gpt-4.1-mini"])
    reopened.reloadRoutes()
    #expect(reopened.models(inPool: "small", planId: plan) == reordered + ["gpt-5-mini"])
    reopened.routeCatalog.removeAll { $0.modelId == "o4-mini" }
    #expect(reopened.models(inPool: "small", planId: plan) == ["gpt-4.1-mini", "gpt-5-mini"])
}

@MainActor
@Test func walletIdentifiesDailyPoolsAndSharedCredentials() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    store.providers = try client.listProviders()
    let openAI = try #require(store.accounts.first { $0.id == "OpenAI" })
    let api = try #require(openAI.plans.first { $0.keyed })
    store.setAllowance(planId: api.id, scope: "daily-tier", value: "lower")
    let meters = store.meters(forPlan: api.id)
    let small = try #require(meters.first { $0.id == "daily:small" })
    let standard = try #require(meters.first { $0.id == "daily:standard" })
    #expect(small.limit == 2_500_000 && small.caption == "Small models · daily free tokens")
    #expect(standard.limit == 250_000 && standard.caption == "Standard models · daily free tokens")
    let openCode = try #require(store.accounts.first { $0.id == "OpenCode" })
    #expect(openCode.keyNames == ["opencode"])
    #expect(openCode.keyLabel("opencode") == "API key")
    #expect(openAI.keyLabel("openai") == "API key")
}

@MainActor
@Test func disconnectOpenCodeRemovesOnlyTheSharedLocalKey() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.setKey(keyName: "opencode", key: "fixture")
    try client.setKey(keyName: "openai", key: "fixture")
    store.providers = try client.listProviders()
    let before = try #require(store.accounts.first { $0.id == "OpenCode" })
    #expect(before.plans.count == 2 && before.plans.allSatisfy(\.ready))
    let order = try client.routePreferences()
    let removed = await store.setKey(keyName: "opencode", key: "")
    #expect(removed)
    let after = try #require(store.accounts.first { $0.id == "OpenCode" })
    #expect(!after.connected && after.plans.map(\.id) == before.plans.map(\.id))
    #expect(!client.hasKey(keyName: "opencode"))
    #expect(client.hasKey(keyName: "openai"))
    #expect(try client.routePreferences() == order)
}

@MainActor
@Test func catalogMovePersistsOnlyForItsModel() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.upsertProvider(name: "work", url: "https://work.invalid/v1", wire: "chat_completions",
                              needsKey: true, keyName: "work", sessionHeader: nil,
                              models: ["openai/gpt-4.1", "anthropic/claude-sonnet-4.5", "grok-4", "unknown"])
    try client.setKey(keyName: "work", key: "fixture")
    try client.setKey(keyName: "openai", key: "fixture")
    store.reloadRoutes()
    let groups = Dictionary(uniqueKeysWithValues: store.routeCatalog.map { ($0.modelId, $0.maker) })
    #expect(groups["claude-sonnet-4-5"] == "Anthropic")
    #expect(groups["grok-4"] == "xAI")
    #expect(groups["gpt-4.1"] == "OpenAI")
    #expect(groups["unknown"] == "Other")
    let other = store.routes(for: "gpt-4.1-mini")
    let entry = try #require(store.routeCatalog.first { $0.modelId == "gpt-4.1" })
    let first = try #require(entry.routes.first)
    let last = try #require(entry.routes.last)
    let moved = try #require(entry.moving(last.id, to: first.id))
    store.saveRoutes(moved)
    let reopened = AppStore(dataDirectory: home.path)
    #expect(reopened.routes(for: entry.modelId).map(\.id) == moved.map(\.id))
    #expect(reopened.preferredRoute(for: entry.modelId)?.spec == last.spec)
    #expect(reopened.routes(for: "gpt-4.1-mini") == other)
    reopened.saveRoutes(moved, toggled: first)
    let disabled = try #require(reopened.routeCatalog.first { $0.modelId == entry.modelId })
    #expect(disabled.moving(last.id, to: first.id) == nil)
    #expect(try client.replayCheck().ok)
}

@Test func remainingMeterDistinguishesMissingAndExhaustedUsage() {
    func fraction(_ used: UInt64, _ limit: UInt64) -> Double? {
        UiMeter(id: "tokens", label: "Tokens", source: "provider", unit: "tokens", used: used,
                limit: limit, windowStartMs: nil, resetsAtMs: nil, observedMs: nil).fractionRemaining
    }
    #expect(fraction(0, 0) == nil)
    #expect(fraction(110, 100) == 0)
    #expect(fraction(25, 100) == 0.75)
    #expect(PlanStyle("OpenAI API key · work").width == PlanStyle("OpenAI API key").width)
    #expect(PlanStyle("ChatGPT").width > PlanStyle("OpenCode Zen").width)
}
