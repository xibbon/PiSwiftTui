import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

@Suite struct HostGoogleAIUltraTests {
    let provider = KnownProvider.googleAIUltra.rawValue
    let idVariable = "PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_ID"
    let secretVariable = "PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_SECRET"
    let id = "test-client.apps.googleusercontent.com"
    let secret = "test-secret"

    @Test func registrationRequiresBothProcessValues() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("auth.json")
        for environment in [[:], [idVariable: id], [secretVariable: secret],
                            [idVariable: "", secretVariable: secret], [idVariable: id, secretVariable: ""]] {
            let store = makeHostAuthStorage(path: path.path, environment: environment)
            let registry = ModelRegistry(store, directory.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
            #expect(store.googleAIUltraClient == nil)
            #expect(registry.getLoginProviders().compactMap(\.oauth).filter(\.available).count == 9)
            #expect(registry.getAllModels(provider: provider).isEmpty)
        }
        let store = makeHostAuthStorage(path: path.path, environment: [idVariable: id, secretVariable: secret])
        let registry = ModelRegistry(store, directory.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        #expect(store.googleAIUltraClient?.clientId == id)
        #expect(store.googleAIUltraClient?.clientSecret == secret)
        #expect(registry.getLoginProviders().compactMap(\.oauth).filter(\.available).count == 10)
        #expect(registry.getAllModels(provider: provider).count == 4)
        store.set(provider, credential: .oauth(OAuthCredential(access: "test-access", refresh: "test-refresh", expires: nil)))
        let saved = try String(contentsOf: path, encoding: .utf8)
        #expect(!saved.contains(id))
        #expect(!saved.contains(secret))
    }

    @Test(arguments: [false, true])
    func credentialCommandsUseTheAccountWithOrWithoutLocalModels(_ hasModels: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let expires = Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000
        let store = AuthStorage.inMemory([provider: .oauth(OAuthCredential(access: "test-access",
            refresh: "test-refresh", expires: expires))])
        let client = GoogleAIUltraClient(clientId: id, clientSecret: secret)
        if hasModels { store.setGoogleAIUltraClient(client) }
        let registry = ModelRegistry(store, directory.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        #expect(registry.getAllModels(provider: provider).isEmpty == !hasModels)
        if !hasModels {
            let unavailable = await runCredentialPrint(kind: .bearerToken, provider: provider, model: nil,
                registry: registry, authStorage: store)
            #expect(unavailable.exitCode != 0)
            #expect(unavailable.stdout == nil)
            store.setGoogleAIUltraClient(client)
        }
        let status = await runAuthCheck(provider: provider, model: nil, showCredential: false,
            registry: registry, authStorage: store)
        #expect(status.stdout == "Authentication for google-ai-ultra is usable (OAuth, OAuth in auth.json).")
        #expect(status.exitCode == 0)
        let revealed = await runAuthCheck(provider: provider, model: nil, showCredential: true,
            registry: registry, authStorage: store)
        #expect(revealed.stdout?.hasSuffix("\ntest-access") == true)
        let bearer = await runCredentialPrint(kind: .bearerToken, provider: provider, model: nil,
            registry: registry, authStorage: store)
        #expect(bearer.stdout == "test-access")
        #expect(bearer.stderr == nil)
        let key = await runCredentialPrint(kind: .apiKey, provider: provider, model: nil,
            registry: registry, authStorage: store)
        #expect(key.exitCode != 0)
        #expect(key.stdout == nil)
        if hasModels {
            let model = try #require(registry.find(provider, "gemini-4-neon"))
            let byModel = await runCredentialPrint(kind: .bearerToken, provider: nil, model: "\(provider)/\(model.id)",
                registry: registry, authStorage: store)
            #expect(byModel.stdout == "test-access")
            #expect(await hasStartupCredential(model, registry: registry))
            let manager = SessionManager.inMemory(directory.path)
            manager.appendMessage(.user(UserMessage(content: .text("test"))))
            manager.appendModelChange(provider, model.id)
            let selection = await findInitialModelForSession(Args(), [], .inMemory(), registry,
                                                              manager.buildSessionContext(), false)
            #expect(selection.model?.provider == provider && selection.model?.id == model.id)
            let auth = await resolveCLIModelAuth(registry: registry, model: model,
                                                 sessionId: manager.getSessionId(), hookRunner: nil)
            #expect(auth.apiKey == nil)
            #expect(auth.headers == ["Authorization": "Bearer test-access"])
        }
        store.set(provider, credential: .apiKey(ApiKeyCredential(key: "wrong-method")))
        let wrong = await runCredentialPrint(kind: .apiKey, provider: provider, model: nil,
            registry: registry, authStorage: store)
        #expect(wrong.exitCode != 0)
        #expect(wrong.stdout == nil)
    }
}

extension HostGoogleAIUltraTests {
    @Test func replayUsesCurrentAccountAndStopsAfterLogout() async throws {
        func credential(_ access: String) -> AuthCredential {
            .oauth(OAuthCredential(access: access, refresh: "test-refresh", expires: 4_000_000_000_000))
        }
        let nextCredential = credential("new-test-token")
        let storage = AuthStorage.inMemory([provider: credential("old-test-token")])
        storage.setGoogleAIUltraClient(.init(clientId: id, clientSecret: secret))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let registry = ModelRegistry(storage, directory.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let requests = LockedState<[SimpleStreamOptions]>([])
        let modelId = "test-cache-model"
        registry.registerProvider(HookProviderConfig(provider: provider, api: .googleInteractions,
            baseUrl: "https://example.invalid", streamSimple: { model, _, options in
                if let options { requests.withLock { $0.append(options) } }
                let stream = AssistantMessageEventStream()
                stream.end(AssistantMessage(content: [], api: model.api, provider: model.provider, model: model.id,
                    usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .stop))
                return stream
            }, models: [HookProviderModel(id: modelId, promptCache: .init(short: 11))]), sourceId: "test")
        defer { registry.unregisterProviders(sourceId: "test") }
        let model = try #require(registry.find(provider, modelId))
        let manager = SessionManager.inMemory(directory.path)
        let policy = CLIClientIdentityPolicy(.inMemory())
        let replay = makeCLICacheReplay(registry: registry, policy: policy, hookRunner: nil)
        let warmer = CacheWarmer(stream: replay, sessionManager: manager, getMode: { .streaming },
            decide: { _ in
                storage.set(provider, credential: nextCredential)
                return .warm
            }, clock: .init(nowMs: { 0 }, sleepMs: { _ in try await Task.sleep(for: .milliseconds(20)) }))
        defer { warmer.cancelImmediately() }
        let agent = Agent(AgentOptions(initialState: AgentState(model: model)))
        let stream = makeCLIAgentStream(registry: registry, policy: policy, sessionManager: manager,
                                        agentBox: LockedState(agent), cacheWarmer: warmer)
        let options = SimpleStreamOptions(sessionId: manager.getSessionId(),
            headers: ["aUtHoRiZaTiOn": "Bearer old-test-token", "X-Example": "keep"])
        let context = Context(messages: [.user(UserMessage(content: .text("test")))])
        _ = try await stream(model, normalizeContext(context), options).result()
        let deadline = ContinuousClock.now + .seconds(5)
        while requests.withLock({ $0.count }) < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await warmer.cancel()
        let captured = requests.withLock { $0 }
        try #require(captured.count >= 2)
        #expect(providerHeaderValue(captured[0].headers, name: "Authorization") == "Bearer old-test-token")
        #expect(providerHeaderValue(captured[1].headers, name: "Authorization") == "Bearer new-test-token")
        #expect(providerHeaderValue(captured[1].headers, name: "X-Example") == "keep")
        #expect(captured[1].apiKey == nil)

        storage.remove(provider)
        do {
            _ = try await replay(model, context, options)
            Issue.record("Cache replay accepted a saved header after logout")
        } catch AgentSessionError.missingApiKey(let missingProvider) {
            #expect(missingProvider == provider)
        }
        #expect(requests.withLock { $0.count } == captured.count)
    }
}
