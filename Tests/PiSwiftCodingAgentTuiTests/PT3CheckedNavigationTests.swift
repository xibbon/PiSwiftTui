import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import Testing
@testable import PiSwiftCodingAgent
@testable import PiSwiftCodingAgentTui

private final class PT3Terminal: Terminal {
    var columns = 100
    var rows = 24
    var kittyProtocolActive = false
    func start(onInput: @escaping (String) -> Void, onResize: @escaping () -> Void) {}
    func stop() {}
    func drainInput(maxMs: Int, idleMs: Int) {}
    func write(_ data: String) {}
    func moveBy(lines: Int) {}
    func hideCursor() {}
    func showCursor() {}
    func clearLine() {}
    func clearFromCursor() {}
    func clearScreen() {}
    func setTitle(_ title: String) {}
}

private actor PT3Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor
private struct TreeHost {
    let manager = SessionManager.inMemory("/tmp")
    let preparations = LockedState<[TreePreparation]>([])
    let tui = TUI(terminal: PT3Terminal())
    let session: AgentSession
    let editor: CustomEditor
    let mode: InteractiveMode

    init(cancel: Bool = false, input: HookHandler? = nil) {
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let api = HookAPI()
        api.on("session_before_tree") { [preparations] (event: SessionBeforeTreeEvent, _: HookContext) in
            preparations.withLock { $0.append(event.preparation) }
            return SessionBeforeTreeResult(cancel: cancel)
        }
        var handlers = api.handlers
        if let input { handlers["input"] = [input] }
        let hook = LoadedHook(path: "tree", resolvedPath: "tree", handlers: handlers, isExtension: true)
        let runner = HookRunner([hook], manager.getCwd(), manager, registry)
        session = t3aSession(manager: manager, registry: registry, runner: runner)
        editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        mode = InteractiveMode(session: session, tui: tui, editor: editor)
    }

    func openTree() async throws -> TreeSelectorComponent {
        await mode.handleEditorSubmit("/tree")
        return try #require(tui.getFocusedComponent() as? TreeSelectorComponent)
    }

    func hasStatus(_ status: String) -> Bool {
        mode.chatContainer.render(width: 100).joined().contains(status)
    }
}

@MainActor @Suite("PT3 checked navigation", .serialized)
struct PT3CheckedNavigationTests {
    private func host() -> (AgentSession, HookRunner, InteractiveMode) {
        let manager = SessionManager.inMemory("/tmp")
        let auth = AuthStorage.inMemory()
        auth.setRuntimeApiKey("test", "test-key")
        let registry = ModelRegistry(auth, nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let runner = HookRunner([], "/tmp", manager, registry)
        let session = t3aSession(manager: manager, registry: registry, runner: runner)
        let tui = TUI(terminal: PT3Terminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        return (session, runner, InteractiveMode(session: session, tui: tui, editor: editor))
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test(arguments: ["  ", "keep this draft"])
    func treeRestoresSelectedUserLeaf(draft: String) async throws {
        let host = TreeHost()
        defer { host.session.dispose() }
        let parent = host.manager.appendMessage(.assistant(t3aAssistant()))
        let user = host.manager.appendMessage(.user(UserMessage(content: .text("retry me"))))
        let selector = try await host.openTree()
        host.editor.setText(draft)
        selector.handleInput("\r")

        #expect(await waitUntil { host.hasStatus("Navigated to selected point") })
        #expect(host.tui.getFocusedComponent() === host.editor)
        #expect(host.manager.getLeafId() == parent)
        #expect(host.editor.getText() == (draft == "  " ? "retry me" : draft))
        let preparations = host.preparations.withLock { $0 }
        #expect(preparations.map(\.targetId) == [user])
        #expect(preparations.map(\.userWantsSummary) == [false])
    }

    @Test(arguments: [false, true])
    func treeChecksLiveAssistantLeaf(advanceAfterOpening: Bool) async throws {
        let host = TreeHost()
        defer { host.session.dispose() }
        let selected = host.manager.appendMessage(.assistant(t3aAssistant()))
        let selector = try await host.openTree()
        if advanceAfterOpening {
            host.manager.appendMessage(.user(UserMessage(content: .text("later"))))
        }
        selector.handleInput("\r")

        let status = advanceAfterOpening ? "Navigated to selected point" : "Already at this point"
        #expect(await waitUntil { host.hasStatus(status) })
        #expect(host.tui.getFocusedComponent() === host.editor)
        #expect(host.manager.getLeafId() == selected)
        #expect(host.preparations.withLock { $0.map(\.targetId) } == (advanceAfterOpening ? [selected] : []))
    }

    @Test func treeHonorsNavigationVeto() async throws {
        let host = TreeHost(cancel: true)
        defer { host.session.dispose() }
        let user = host.manager.appendMessage(.user(UserMessage(content: .text("retry me"))))
        let selector = try await host.openTree()
        selector.handleInput("\r")
        #expect(await waitUntil { host.hasStatus("Navigation cancelled") })
        #expect(host.manager.getLeafId() == user)
        #expect(host.editor.getText().isEmpty)
    }

    @Test func treeReportsPendingPreflightWhileIdle() async throws {
        let holdingInput = LockedState(false)
        let release = AsyncStream<Void>.makeStream()
        let host = TreeHost { _, _ in
            holdingInput.withLock { $0 = true }
            for await _ in release.stream {}
            return InputEventResult.handled
        }
        defer { host.session.dispose() }
        let user = host.manager.appendMessage(.user(UserMessage(content: .text("retry me"))))
        let prompt = Task { try await host.session.prompt("held") }
        defer { release.continuation.finish() }
        try #require(await waitUntil { holdingInput.withLock { $0 } })
        #expect(!host.session.isStreaming)
        let selector = try await host.openTree()
        selector.handleInput("\r")
        #expect(await waitUntil { host.hasStatus("Wait for the current response to finish before navigating the session tree.") })
        #expect(host.manager.getLeafId() == user)
        #expect(host.preparations.withLock { $0.isEmpty })
        release.continuation.finish()
        try await prompt.value
    }

    // v1.5.2 c3b938e3e, suite/regressions/9221-reload-during-tool.test.ts.
    @Test("reload and tree navigation report an active response")
    func responseGuardsReachTheTranscript() async throws {
        let (session, runner, mode) = host()
        defer { session.dispose() }
        await mode.initializeHooksAndCustomTools()
        session.agent.streamFn = { model, _, options in
            let stream = AssistantMessageEventStream()
            Task {
                while options.signal?.isCancelled != true {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                stream.push(.error(reason: .aborted, error: AssistantMessage(
                    content: [], api: model.api, provider: model.provider, model: model.id,
                    usage: t3aUsage(), stopReason: .aborted)))
            }
            return stream
        }
        let running = Task { try? await session.prompt("running") }
        #expect(await waitUntil { session.isStreaming })
        await mode.handleReloadCommand()
        let result = await runner.createCommandContext().navigateTree("unknown", nil)
        #expect(result.cancelled)
        let transcript = mode.chatContainer.render(width: 180).joined(separator: "\n")
        #expect(transcript.contains("Wait for the current response to finish before reloading."))
        #expect(transcript.contains("Wait for the current response to finish before navigating the session tree."))
        await session.abort()
        await running.value
    }

    // v1.5.2 c3b938e3e and 8a3e163b0, agent-session.ts:2182,3817,4135.
    @Test("reload, tree navigation, and prompt report compaction")
    func compactionGuardsReachTheTranscript() async {
        let (session, runner, mode) = host()
        defer { session.dispose() }
        await mode.initializeHooksAndCustomTools()
        let gate = PT3Gate()
        let started = LockedState(false)
        let compactBlock: @Sendable () async throws -> CompactionResult? = {
            started.withLock { $0 = true }
            await gate.wait()
            return nil
        }
        let compacting = Task {
            await session.runAutoCompaction(reason: .threshold, willRetry: false, compactBlock: compactBlock)
        }
        #expect(await waitUntil { started.withLock { $0 } })
        await mode.handleReloadCommand()
        let result = await runner.createCommandContext().navigateTree("unknown", nil)
        #expect(result.cancelled)
        await mode.prompt("overlap", images: nil)
        let transcript = mode.chatContainer.render(width: 180).joined(separator: "\n")
        #expect(transcript.contains("Wait for compaction to finish before reloading."))
        #expect(transcript.contains("Wait for the current compaction or tree navigation to finish before navigating the session tree."))
        #expect(transcript.contains("Cannot submit a prompt while compaction is in progress. Wait for compaction to finish and retry."))
        await gate.release()
        await compacting.value
    }
}
