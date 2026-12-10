import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@Suite struct CT1RpcModelTests {
    private func responseData(_ command: String, _ arguments: [String: Any] = [:],
                              session: AgentSession) async throws -> [String: Any] {
        let response = try await handleRpcCommand(command, arguments, session, RpcOutput(write: { _ in }))
        let bytes = try JSONSerialization.data(withJSONObject: response)
        let wire = try #require(decodeRpcLine(String(decoding: bytes, as: UTF8.self)))
        #expect(wire.object["success"] as? Bool == true)
        return try #require(wire.object["data"] as? [String: Any])
    }

    private func checkModel(_ raw: [String: Any], _ expected: HookProviderModel) throws {
        #expect(raw.keys.contains("rank") == (expected.rank != nil))
        #expect(raw.keys.contains("label") == (expected.label != nil))
        let model = try #require(decodeModel(raw))
        #expect(model.id == expected.id)
        #expect(model.rank == expected.rank)
        #expect(model.label == expected.label)
        #expect(model.api == .googleInteractions)
    }

    @Test func modelMetadataSurvivesAllFourRpcCommands() async throws {
        let zero = HookProviderModel(id: "zero", rank: 0, label: "")
        let fractional = HookProviderModel(id: "fractional", rank: 1.25)
        let labeled = HookProviderModel(id: "labeled", label: "Display label")
        let plain = HookProviderModel(id: "plain")
        let fixtures = [zero, fractional, labeled, plain]
        let provider = "ct1-rpc"
        let auth = AuthStorage.inMemory()
        auth.setRuntimeApiKey(provider, "test-key")
        let registry = ModelRegistry(auth, nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.registerProvider(HookProviderConfig(provider: provider, api: .googleInteractions,
            baseUrl: "https://example.invalid", models: fixtures), sourceId: provider)
        let first = try #require(registry.find(provider, zero.id))
        let next = try #require(registry.find(provider, fractional.id))
        let session = t3aSession(model: first, registry: registry)
        defer { session.dispose() }
        session.setScopedModels([ScopedModel(model: first), ScopedModel(model: next)])

        let state = try await responseData("get_state", session: session)
        try checkModel(try #require(state["model"] as? [String: Any]), zero)
        let cycled = try await responseData("cycle_model", session: session)
        try checkModel(try #require(cycled["model"] as? [String: Any]), fractional)
        let selected = try await responseData("set_model", ["provider": provider, "modelId": labeled.id], session: session)
        try checkModel(selected, labeled)
        let available = try await responseData("get_available_models", session: session)
        let models = try #require(available["models"] as? [[String: Any]])
        for fixture in fixtures {
            let raw = try #require(models.first { $0["provider"] as? String == provider && $0["id"] as? String == fixture.id })
            try checkModel(raw, fixture)
        }
    }

    @Test func olderRpcModelWithoutMetadataKeepsUnknownApiFallback() throws {
        let model = try #require(decodeModel(["id": "legacy", "api": "unknown-api"]))
        #expect(model.rank == nil)
        #expect(model.label == nil)
        #expect(model.api == .openAIResponses)
    }
}
