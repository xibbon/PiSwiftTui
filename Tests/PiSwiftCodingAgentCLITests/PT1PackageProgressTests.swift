import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

@Suite("PT1 interactive package progress")
struct PT1PackageProgressTests {
    // pi-mono v1.6.0 main.ts:787–796,1034–1038: startup announcements stop before the TUI starts.
    @Test func startupInstallStartGoesToStderrThenEventsGoToChat() {
        let startup = LockedState<[String]>([])
        let chat = LockedState<[String]>([])
        let host = PackageProgressHost(announceStartup: true, writeStartup: { message in
            startup.withLock { $0.append(message) }
        })
        host.setChatHandler { event in
            chat.withLock { $0.append("\(event.type):\(event.message ?? "")") }
        }
        let progress = host.onPackageProgress
        progress(ProgressEvent(type: "start", action: "install", source: "npm:one",
            message: "Installing npm:one..."))
        progress(ProgressEvent(type: "error", action: "install", source: "npm:one",
            message: "failed"))
        #expect(startup.withLock { $0 } == ["Installing npm:one..."])
        #expect(chat.withLock { $0 }.isEmpty)

        host.stopStartupAnnouncements()
        progress(ProgressEvent(type: "start", action: "install", source: "git:two",
            message: "Installing git:two..."))
        progress(ProgressEvent(type: "error", action: "install", source: "git:two",
            message: "captured output tail; configure a credential helper or ssh agent"))
        #expect(startup.withLock { $0 } == ["Installing npm:one..."])
        #expect(chat.withLock { $0 } == [
            "start:Installing git:two...",
            "error:captured output tail; configure a credential helper or ssh agent",
        ])
    }

    // C2-report.md §6: manually built CLI sessions must carry construction diagnostics to the runtime.
    @Test func factoryCarriesModelScopeDiagnosticsIntoRuntimeOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pt1-package-progress-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = SettingsManager.inMemory()
        let auth = AuthStorage.inMemory()
        let registry = ModelRegistry(auth, root.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let manager = SessionManager.create(root.path, root.path)
        let policy = CLIClientIdentityPolicy(settings)
        var parsed = Args()
        parsed.noExtensions = true
        parsed.noSkills = true
        parsed.offline = true
        let diagnostic = ResourceDiagnostic(type: "warning", message: "Unmatched model scope")
        let bundle = try await buildCLISession(
            cwd: root.path, agentDir: root.path, sessionManager: manager,
            parsed: parsed, extensions: [], settingsManager: settings, projectTrusted: true,
            authStorage: auth, modelRegistry: registry, clientIdentityPolicy: policy,
            eventBus: createEventBus(), scopedModels: [], initialModel: nil,
            initialThinking: .off, sessionContext: manager.buildSessionContext(),
            shouldPrintMessages: false, isInteractive: true, resolvedOffline: true,
            isReplacement: false, packageProgress: PackageProgressHost(announceStartup: false),
            constructionDiagnostics: [diagnostic]
        )
        defer { bundle.session.dispose() }
        let runtime = AgentSessionRuntime(agentDir: root.path, factory: { _ in bundle.session },
            initialSession: bundle.session)
        defer { runtime.dispose() }
        #expect(runtime.takeUnreportedDiagnostics().contains {
            $0.type == diagnostic.type && $0.message == diagnostic.message
        })
        #expect(runtime.takeUnreportedDiagnostics().isEmpty)
    }

    // pi-mono v1.6.0 main.ts:924–930: a restored-model fallback is a once-only warning.
    @Test func interactiveRestoredModelFallbackIsReportedOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pt1-model-fallback-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = SettingsManager.inMemory()
        settings.setDefaultModelAndProvider("fake", "fake-model")
        let auth = AuthStorage.inMemory(["fake": .apiKey(ApiKeyCredential(key: "test"))])
        let registry = ModelRegistry(auth, root.path, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.registerProvider(HookProviderConfig(provider: "fake", api: .openAICompletions,
            baseUrl: "https://provider.invalid", models: [HookProviderModel(id: "fake-model")]),
            sourceId: "test")
        let manager = SessionManager.inMemory(root.path)
        manager.appendMessage(.user(UserMessage(content: .text("hello"))))
        manager.appendModelChange("gone", "missing-model")
        let context = manager.buildSessionContext()
        let selection = await findInitialModelForSession(Args(), [], settings, registry, context, false)
        #expect(selection.model?.id == "fake-model")
        let diagnostic = try #require(selection.fallbackDiagnostic)
        #expect(diagnostic.type == "warning")
        #expect(diagnostic.message == "Could not restore model gone/missing-model. Using fake/fake-model")

        var parsed = Args()
        parsed.noExtensions = true
        parsed.noSkills = true
        parsed.offline = true
        let bundle = try await buildCLISession(cwd: root.path, agentDir: root.path,
            sessionManager: manager, parsed: parsed, extensions: [], settingsManager: settings,
            projectTrusted: true, authStorage: auth, modelRegistry: registry,
            clientIdentityPolicy: CLIClientIdentityPolicy(settings), eventBus: createEventBus(),
            scopedModels: [], initialModel: selection.model, initialThinking: .off,
            sessionContext: context, shouldPrintMessages: false, isInteractive: true,
            resolvedOffline: true, isReplacement: false,
            packageProgress: PackageProgressHost(announceStartup: false),
            constructionDiagnostics: [diagnostic])
        defer { bundle.session.dispose() }
        let runtime = AgentSessionRuntime(agentDir: root.path, factory: { _ in bundle.session },
            initialSession: bundle.session)
        defer { runtime.dispose() }
        #expect(runtime.takeUnreportedDiagnostics().filter {
            $0.message == diagnostic.message
        }.count == 1)
        #expect(runtime.takeUnreportedDiagnostics().isEmpty)
    }
}
