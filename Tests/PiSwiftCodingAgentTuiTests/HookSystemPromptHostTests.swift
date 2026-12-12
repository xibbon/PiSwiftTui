import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private struct HookSystemPromptHost {
    private struct Observation: Sendable {
        let mode: HookMode
        let prompt: String?
    }

    let session: AgentSession
    let first: Model
    let second: Model
    private let initialPrompt: String
    private let observations = LockedState<[String: Observation]>([:])

    init() throws {
        let provider = "hook-prompt-test"
        let alpha = HookProviderModel(id: "fixture-alpha")
        let beta = HookProviderModel(id: "fixture-beta")
        let auth = AuthStorage.inMemory()
        auth.setRuntimeApiKey(provider, "test-key")
        let registry = ModelRegistry(auth, nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.registerProvider(HookProviderConfig(provider: provider, api: .openAIResponses,
            baseUrl: "https://example.invalid", models: [alpha, beta]), sourceId: provider)
        first = try #require(registry.find(provider, alpha.id))
        second = try #require(registry.find(provider, beta.id))

        let observe: HookHandler = { [observations] event, context in
            let observation = Observation(mode: context.mode, prompt: context.getSystemPrompt())
            observations.withLock { $0[event.type] = observation }
            return nil
        }
        let hook = LoadedHook(path: "<hook-prompt-test>", resolvedPath: "<hook-prompt-test>",
            handlers: ["session_start": [observe], "model_select": [observe]], isExtension: true)
        let manager = SessionManager.inMemory("/tmp")
        let runner = HookRunner([hook], manager.getCwd(), manager, registry)
        session = t3aSession(model: first, manager: manager, registry: registry, runner: runner)
        initialPrompt = try session.systemPrompt
    }

    func checkPrompts(mode: HookMode) throws {
        #expect(session.messages.isEmpty, "The session ran without a model request")
        #expect(session.agent.state.model.id == second.id)
        let captured = observations.withLock { $0 }
        let start = try #require(captured["session_start"])
        let selected = try #require(captured["model_select"])
        #expect(start.mode == mode)
        #expect(selected.mode == mode)

        let startupPrompt = start.prompt ?? ""
        #expect(!startupPrompt.isEmpty, "session_start has a prompt before the first request")
        let startupMatches = start.prompt == initialPrompt
        #expect(startupMatches, "session_start uses the effective session prompt")
        #expect(startupPrompt.split(separator: "\n").contains(
            "You are powered by the model \(first.name) (provider: \(first.provider))."))

        let switchedPrompt = selected.prompt ?? ""
        let switchedMatches = selected.prompt == (try session.systemPrompt)
        #expect(switchedMatches, "model_select uses the effective session prompt before the next request")
        #expect(switchedPrompt.split(separator: "\n").contains(
            "You are powered by the model \(second.name) (provider: \(second.provider))."))
        #expect(!switchedPrompt.contains(first.name))
    }
}

@Suite struct HookSystemPromptHostTests {
    @MainActor @Test func interactiveHookReadsEffectivePrompt() async throws {
        let host = try HookSystemPromptHost()
        defer { host.session.dispose() }
        let mode = InteractiveMode(session: host.session, version: "test", offline: true)
        await mode.initializeHooksAndCustomTools()
        await host.session.startExtensions()
        try await host.session.setModel(host.second, options: ModelMutationOptions(persist: false))
        try host.checkPrompts(mode: .tui)
    }

    @Test func printHookReadsEffectivePrompt() async throws {
        let host = try HookSystemPromptHost()
        defer { host.session.dispose() }
        let output = PrintModeOutput(writeString: { _ in }, writeError: { Issue.record("Print error: \($0)") }, flush: {})
        let status = try await runPrintMode(host.session, .text, [], output: output)
        #expect(status == 0)
        try await host.session.setModel(host.second, options: ModelMutationOptions(persist: false))
        try host.checkPrompts(mode: .print)
    }

    @Test func rpcHookReadsEffectivePrompt() async throws {
        let host = try HookSystemPromptHost()
        defer { host.session.dispose() }
        let command = """
        {"id":"switch","type":"set_model","provider":"\(host.second.provider)","modelId":"\(host.second.id)"}
        """
        let input = LockedState<String?>(command)
        let success = LockedState(false)
        let output = RpcOutput(writeLine: { line in
            guard let response = decodeRpcLine(line), response.object["id"] as? String == "switch" else { return }
            success.withLock { $0 = response.object["success"] as? Bool == true }
        }, writeError: { Issue.record("RPC error: \($0)") }, useColor: false)
        await runRpcMode(host.session, output: output, readInputLine: { input.withLock { $0.take() } })
        #expect(success.withLock { $0 })
        try host.checkPrompts(mode: .rpc)
    }
}
