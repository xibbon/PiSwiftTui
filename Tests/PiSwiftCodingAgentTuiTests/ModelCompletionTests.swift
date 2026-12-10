import MiniTui
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor
struct ModelCompletionTests {
    private func register(_ provider: String, models: [HookProviderModel], in registry: ModelRegistry) {
        registry.registerProvider(HookProviderConfig(provider: provider, api: .openAIResponses,
            baseUrl: "https://example.invalid", models: models), sourceId: provider)
    }

    private func suggestions(_ provider: CombinedAutocompleteProvider, _ query: String)
        -> (items: [AutocompleteItem], prefix: String)? {
        let line = "/model " + query
        return provider.getSuggestions(lines: [line], cursorLine: 0, cursorCol: line.count)
    }

    @Test func scopedModelCompletionUsesRankAndLabelAndInsertsQualifiedID() throws {
        let session = t3aSession()
        defer { session.dispose() }
        let mode = InteractiveMode(session: session, version: "test")
        let provider = CombinedAutocompleteProvider(commands: [mode.modelSlashCommand()])
        let plain = t3aModel("engine-2")
        let ranked = Model(id: "engine-1", name: "engine-1", api: plain.api, provider: plain.provider,
            baseUrl: plain.baseUrl, reasoning: plain.reasoning, input: plain.input, cost: plain.cost,
            contextWindow: plain.contextWindow, maxTokens: plain.maxTokens, rank: 2.5, label: "Enterprise")
        session.setScopedModels([ScopedModel(model: ranked), ScopedModel(model: plain)])

        #expect(suggestions(provider, "")?.items.map(\.label) == ["engine-1", "engine-2"])
        let matches = try #require(suggestions(provider, "engine"))
        #expect(matches.items.map(\.label) == ["engine-2", "engine-1"])
        #expect(matches.items.map(\.description) == ["test", "test · Enterprise"])

        let byLabel = try #require(suggestions(provider, "Enterprise"))
        let item = try #require(byLabel.items.first)
        #expect(byLabel.items.count == 1)
        #expect(item.value == "test/engine-1")
        let line = "/model Enterprise"
        let applied = provider.applyCompletion(lines: [line], cursorLine: 0, cursorCol: line.count,
            item: item, prefix: byLabel.prefix)
        #expect(applied.lines == ["/model test/engine-1"])
        #expect(applied.cursorCol == "/model test/engine-1".count)
        #expect(suggestions(provider, "zzzzzzzz") == nil)
    }

    @Test func completionTracksSessionScopeCredentialsAndReplacement() async throws {
        let registry = loginTestRegistry()
        let oldID = "ct1-model-old"
        let newID = "ct1-model-new"
        let providerID = "ct1-model-provider"
        register(providerID, models: [HookProviderModel(id: oldID)], in: registry)
        let session = t3aSession(registry: registry)
        defer { session.dispose() }
        let mode = InteractiveMode(session: session, version: "test")
        let provider = CombinedAutocompleteProvider(commands: [mode.modelSlashCommand()])

        _ = try #require(registry.find(providerID, oldID))
        await mode.refreshAvailableModels(session)
        #expect(suggestions(provider, oldID) == nil)
        registry.authStorage.setRuntimeApiKey(providerID, "test")
        await mode.refreshAvailableModels(session)
        #expect(suggestions(provider, oldID)?.items.map(\.value) == ["\(providerID)/\(oldID)"])

        session.setScopedModels([ScopedModel(model: t3aModel("ct1-scope-only"))])
        #expect(suggestions(provider, oldID) == nil)
        #expect(suggestions(provider, "")?.items.map(\.value) == ["test/ct1-scope-only"])
        session.setScopedModels([])
        #expect(suggestions(provider, oldID)?.items.count == 1)

        let nextRegistry = loginTestRegistry()
        register(providerID, models: [HookProviderModel(id: newID)], in: nextRegistry)
        nextRegistry.authStorage.setRuntimeApiKey(providerID, "test")
        let next = t3aSession(registry: nextRegistry)
        defer { next.dispose() }
        await mode.rebindSession(next)
        let replacementValues = suggestions(provider, "")?.items.map(\.value) ?? []
        #expect(!replacementValues.contains("\(providerID)/\(oldID)"))
        #expect(suggestions(provider, newID)?.items.map(\.value) == ["\(providerID)/\(newID)"])
        nextRegistry.authStorage.removeRuntimeApiKey(providerID)
        await mode.refreshAvailableModels(next)
        #expect(suggestions(provider, newID) == nil)
    }
}
