import ArityCore
import Foundation
import Testing
@testable import Arity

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
