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
