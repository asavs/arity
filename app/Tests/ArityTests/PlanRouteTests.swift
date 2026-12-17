import ArityCore
import Foundation
import Testing
@testable import Arity

@MainActor
@Test func accountRowsKeepWireChoiceSeparateFromModelPriority() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.setKey(keyName: "openai", key: "fixture")
    try client.upsertProvider(name: "work", url: "https://api.openai.com/v1/", wire: "responses",
                              needsKey: true, keyName: "work", sessionHeader: nil, models: ["gpt-4.1"])
    store.providers = try client.listProviders()
    store.models = try client.availableModels()
    let model = "gpt-4.1"
    var routes = store.routes(for: model)
    #expect(routes.count == 2)
    let personal = try #require(routes.first { $0.title == "OpenAI API key" })
    let chat = try #require(personal.endpoints.first { $0.provider == "openai-chat" })
    #expect(personal.endpoints.count == 2)
    #expect(routes.first { $0.title == "OpenAI API key · work" }?.ready == false)
    store.saveRoutes(routes, preferredWire: chat)
    #expect(store.resolvedSpec("openai:gpt-4.1") == chat.spec)
    #expect(personal.complimentaryPool == "standard" && personal.meters.isEmpty)
    store.setAllowance(personal, scope: "daily-tier", value: "lower")
    let metered = try #require(store.routes(for: model).first)
    #expect(metered.allowance.contains("complimentary"))
    #expect(metered.meters.first?.source == "arity" && metered.meters.first?.limit == 250_000)
    routes = store.routes(for: model)
    store.saveRoutes(routes, toggled: personal)
    #expect(store.resolvedSpec(chat.spec) == nil)
    #expect(store.preferredRoute(for: "gpt-4.1-mini") != nil)
    let reopened = AppStore(dataDirectory: home.path)
    reopened.models = store.models
    reopened.providers = store.providers
    #expect(reopened.routes(for: model).last?.enabled == false)
    #expect(reopened.allowanceValue(personal, scope: "daily-tier") == "lower")
}

@MainActor
@Test func providersNamingOneModelDifferentlyShareItsRoutes() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.setKey(keyName: "router", key: "fixture")
    try client.upsertProvider(name: "router", url: "https://openrouter.ai/api/v1", wire: "chat_completions",
                              needsKey: true, keyName: "router", sessionHeader: nil,
                              models: ["openai/gpt-4.1", "openai/gpt-4.1:free"])
    store.models = try client.availableModels()
    store.reloadRoutes()
    #expect(store.modelIDs.contains("gpt-6.2-sol"))
    #expect(!store.pickerModelIDs.contains("gpt-6.2-sol"))
    #expect(store.catalogModel(for: "router:openai/gpt-4.1:free") == "gpt-4.1")
    let routes = store.routes(for: "gpt-4.1")
    let free = try #require(routes.first { $0.spec == "router:openai/gpt-4.1:free" })
    #expect(routes.count == 3 && Set(routes.map(\.id)).count == 3)
    store.saveRoutes([free] + routes.filter { $0.id != free.id })
    #expect(store.preferredRoute(for: "gpt-4.1")?.spec == free.spec)
    #expect(store.resolvedSpec("openai:gpt-4.1") == free.spec)
}

@MainActor
@Test func localRouteTitlesKeepDistinctWireSuffixes() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    let wires = ["mlx-community/Qwen3.5-4B-MLX-4bit", "qwen3.5-4b"]
    for name in ["mlx", "studio"] {
        try client.upsertProvider(name: name, url: "http://localhost:8080/v1", wire: "chat_completions",
                                  needsKey: false, keyName: name, sessionHeader: nil, models: wires)
    }
    store.reloadRoutes()
    let routes = store.routes(for: "qwen3.5-4b")
    #expect(Set(routes.map(\.id)).count == 4)
    for wire in wires {
        let local = try #require(routes.first { $0.spec == "mlx:\(wire)" })
        #expect(local.account == "This Mac")
        #expect(local.displayTitle == "Local server · \(wire)")
        let custom = try #require(routes.first { $0.spec == "studio:\(wire)" })
        #expect(custom.displayTitle == "studio · \(wire)")
    }
}

@MainActor
@Test func namedLoopbackServerKeepsItsIdentity() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.upsertProvider(name: "studio", url: "http://localhost:9001/v1", wire: "chat_completions",
                              needsKey: false, keyName: "studio", sessionHeader: nil, models: ["studio-model"])
    store.providers = try client.listProviders()
    store.models = try client.availableModels()
    let studio = try #require(store.accounts.first { $0.id == "studio" })
    #expect(studio.displayName == "studio")
    let model = try #require(store.routeCatalog.first { $0.modelId == "studio-model" })
    #expect(store.routeSummary(model) == "studio")
    #expect(store.unavailableReason(model) == "studio not reachable")
    #expect(model.routes.first?.spec == "studio:studio-model")
}

@MainActor
@Test func settingsLensGroupsAccountsAndRanksThemPerModel() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    let client = try #require(store.client)
    try client.setKey(keyName: "openai", key: "fixture")
    try client.setKey(keyName: "router", key: "fixture")
    try client.upsertProvider(name: "router", url: "https://openrouter.ai/api/v1", wire: "chat_completions",
                              needsKey: true, keyName: "router", sessionHeader: nil, models: ["openai/gpt-4.1"])
    store.providers = try client.listProviders()
    store.models = try client.availableModels()

    let accounts = store.accounts
    #expect(accounts.map(\.id) == ["OpenAI", "This Mac", "OpenCode", "Nous", "router"])
    let openAI = try #require(accounts.first)
    #expect(openAI.connected && openAI.keyNames == ["openai"])
    #expect(Set(openAI.plans.map(\.title)) == ["ChatGPT", "OpenAI API key"])
    #expect(openAI.plans.first { $0.title == "OpenAI API key" }?.providers.count == 2)
    let openCode = try #require(accounts.first { $0.id == "OpenCode" })
    #expect(!openCode.connected && openCode.plans.count == 2 && openCode.keyNames == ["opencode"])
    #expect(accounts.first { $0.id == "router" }?.custom == true)

    let sections = store.modelSections(account: nil, query: "")
    #expect(sections.ready.map(\.modelId).prefix(3) == ["o4-mini", "gpt-4.1", "gpt-4.1-mini"])
    #expect(sections.unavailable.first?.modelId == "gpt-6.2-sol")
    let local = try #require(sections.unavailable.first { $0.modelId == "qwen3.5-4b" })
    #expect(store.unavailableReason(local) == "Local server not reachable")
    #expect(store.routeSummary(local) == "Local server")
    #expect(local.routes.first?.account == "This Mac")
    #expect(accounts.first { $0.id == "This Mac" }?.displayName == "Local server")
    #expect(store.unavailableReason(sections.unavailable[0]) == "Sign in needed")
    #expect(store.modelSections(account: "router", query: "").ready.map(\.modelId) == ["gpt-4.1"])
    #expect(store.modelSections(account: nil, query: "MINI").ready.map(\.modelId) == ["o4-mini", "gpt-4.1-mini"])

    #expect(store.rank(of: "OpenAI", for: "gpt-4.1") == .rank(1))
    #expect(store.rank(of: "router", for: "gpt-4.1") == .rank(2))
    #expect(store.rank(of: "This Mac", for: "gpt-4.1") == .absent)
    let gpt = try #require(store.routeCatalog.first { $0.modelId == "gpt-4.1" })
    #expect(store.routeSummary(gpt) == "OpenAI API key → router")
    store.saveRoutes(gpt.routes, toggled: gpt.routes[0])
    #expect(store.rank(of: "OpenAI", for: "gpt-4.1") == .off)
    #expect(store.rank(of: "router", for: "gpt-4.1") == .rank(1))
}

@MainActor
@Test func accountMetersShowSharedWindowsOnceAndModelLimitsPerModel() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let store = AppStore(dataDirectory: home.path)
    func meter(_ id: String, used: UInt64, observed: Int64?) -> UiMeter {
        UiMeter(id: id, label: id, source: "provider", unit: "requests", used: used, limit: 100,
                windowStartMs: nil, resetsAtMs: nil, observedMs: observed)
    }
    func route(_ model: String, _ meters: [UiMeter]) -> UiPlanRoute {
        UiPlanRoute(planId: "plan", preferenceKey: ":plan:plan", account: "OpenAI", title: "OpenAI API key",
                    modelId: model, endpoints: [], spec: "openai:\(model)", enabled: true, ready: true, oauth: false,
                    allowance: "", complimentaryPool: nil, meters: meters)
    }
    store.routeCatalog = [
        UiModelRoutes(modelId: "a", routes: [route("a", [meter("plan:primary", used: 10, observed: 1), meter("requests", used: 99, observed: 1)])],
                      preferredSpec: nil, pickable: true),
        UiModelRoutes(modelId: "b", routes: [route("b", [meter("plan:primary", used: 30, observed: 2), meter("requests", used: 5, observed: 3)])],
                      preferredSpec: nil, pickable: true),
    ]
    let meters = store.meters(forPlan: "plan")
    #expect(meters.map(\.id) == ["a/requests", "b/requests", "plan:primary"])
    #expect(meters.map(\.used) == [99, 5, 30])
    #expect(meters[0].label == "a · requests")
}
