import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

@Suite("PT3b current session lifecycle")
struct PT3bLifecycleTests {
    @Test func replacementDisposesOldThenOwnerDisposesCurrentOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pi-pt3b-lifecycle-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstManager = SessionManager.create(directory.path, directory.path)
        let nextManager = SessionManager.create(directory.path, directory.path)
        _ = nextManager.appendMessage(.user(UserMessage(content: .text("next"))))
        let nextPath = try #require(nextManager.getSessionFile())
        let first = makeSession(firstManager)
        let next = makeSession(nextManager)
        let cleanup = LockedState<[String]>([])
        let firstID = first.sessionManager.getSessionId()
        let nextID = next.sessionManager.getSessionId()
        let ids = Set([firstID, nextID])
        let unregister = registerSessionResourceCleanup { id in
            if let id, ids.contains(id) { cleanup.withLock { $0.append(id) } }
        }
        defer { unregister() }
        let lifecycle = SessionRunLifecycle()
        lifecycle.install(first)
        let runtime = AgentSessionRuntime(agentDir: directory.path,
            factory: { _ in next }, initialSession: first)
        lifecycle.installRuntime(runtime)
        _ = try await runtime.switchSessionRebinding(nextPath)
        await lifecycle.shutdownAndDispose()
        lifecycle.disposeOnce()
        #expect(cleanup.withLock { $0 } == [firstID, nextID])
    }

    @Test func switchDuringShutdownHookDisposesBothSessionsOnce() async {
        let runtimeRef = LockedState<AgentSessionRuntime?>(nil)
        defer { runtimeRef.withLock { $0 = nil } }
        let firstManager = SessionManager.inMemory("/tmp")
        let nextManager = SessionManager.inMemory("/tmp")
        let ids = [firstManager.getSessionId(), nextManager.getSessionId()]
        let quitHooks = LockedState<[String]>([])
        let toolEvents = LockedState<[String]>([])
        let disposals = LockedState<[String]>([])
        let unregister = registerSessionResourceCleanup { id in
            if let id, ids.contains(id) { disposals.withLock { $0.append(id) } }
        }
        defer { unregister() }
        let tool = CustomTool(name: "observe", label: "Observe", description: "Record shutdown",
            execute: { _, _, _, _, _ in AgentToolResult(content: []) },
            onSession: { event, context in
                if event.reason == .shutdown {
                    toolEvents.withLock { $0.append(context.sessionManager.getSessionId()) }
                }
            })
        let first = makeSession(firstManager, tool: tool) { event, _ in
            if (event as? SessionShutdownEvent)?.reason == .quit {
                quitHooks.withLock { $0.append(ids[0]) }
                let runtime = try #require(runtimeRef.withLock { $0 })
                _ = try await runtime.newSessionRebinding()
            }
            return nil
        }
        let next = makeSession(nextManager, tool: tool) { event, _ in
            if (event as? SessionShutdownEvent)?.reason == .quit {
                quitHooks.withLock { $0.append(ids[1]) }
            }
            return nil
        }
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { _ in next }, initialSession: first)
        runtimeRef.withLock { $0 = runtime }
        let lifecycle = SessionRunLifecycle()
        lifecycle.installRuntime(runtime)
        await lifecycle.shutdownAndDispose()
        await lifecycle.shutdownAndDispose()
        #expect(quitHooks.withLock { $0 } == ids)
        #expect(toolEvents.withLock { $0 } == ids)
        #expect(disposals.withLock { $0 } == ids)
        #expect(runtime.session == nil)
    }

    private func makeSession(_ manager: SessionManager, tool: CustomTool? = nil,
                             onShutdown: HookHandler? = nil) -> AgentSession {
        let settings = SettingsManager.inMemory()
        let registry = ModelRegistry(AuthStorage.inMemory(), nil,
            modelsStore: InMemoryModelsStore(), networkEnabled: false)
        return AgentSession(config: AgentSessionConfig(
            agent: Agent(), sessionManager: manager, settingsManager: settings,
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(
                cwd: manager.getCwd(), settingsManager: settings)),
            hookRunner: onShutdown.map { handler in
                HookRunner([LoadedHook(path: "<test>", resolvedPath: "<test>",
                    handlers: ["session_shutdown": [handler]], isExtension: true)],
                    manager.getCwd(), manager, registry)
            },
            customTools: tool.map { [LoadedCustomTool(path: "<test>", resolvedPath: "<test>", tool: $0)] },
            modelRegistry: registry
        ))
    }
}
