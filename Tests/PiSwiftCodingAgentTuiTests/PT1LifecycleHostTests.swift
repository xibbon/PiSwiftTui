import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private final class PT1LifecycleTerminal: Terminal {
    var columns = 80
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

private final class PT1LifecycleEntryView: Component, Sendable {
    let label: String
    nonisolated init(_ label: String) { self.label = label }
    func render(width: Int) -> [String] { ["entry-\(label)"] }
}

private final class PT1LifecycleLoader: ResourceLoader {
    func getExtensions() -> ExtensionsResult { ExtensionsResult(paths: [], diagnostics: []) }
    func getSkills() -> (skills: [Skill], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getPrompts() -> (prompts: [PromptTemplate], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getThemes() -> (themes: [HookThemeInfo], diagnostics: [ResourceDiagnostic]) { ([], []) }
    func getAgentsFiles() -> [ContextFile] { [] }
    func getSystemPrompt() -> String? { nil }
    func getAppendSystemPrompt() -> [String] { [] }
    func getPathMetadata() -> [String: PathMetadata] { [:] }
    func extendResources(_ paths: ResourceExtensionPaths) {}
    func reload() async {}
}

private final class PT1LifecycleTrace: Sendable {
    let events = LockedState<[String]>([])
    let rendered: AsyncStream<String>
    let continuation: AsyncStream<String>.Continuation

    init() {
        (rendered, continuation) = AsyncStream<String>.makeStream()
    }

    func add(_ event: String) { events.withLock { $0.append(event) } }
    func clear() { events.withLock { $0.removeAll() } }
    func take() -> [String] { events.withLock { $0 } }
}

private func pt1LifecycleSession(_ manager: SessionManager, label: String,
                                 trace: PT1LifecycleTrace) -> AgentSession {
    let model = t3aModel()
    let registry = ModelRegistry(AuthStorage.inMemory(), nil,
        modelsStore: InMemoryModelsStore(), networkEnabled: false)
    let api = HookAPI()
    let didRegisterDiscovery = LockedState(false)
    api.registerEntryRenderer("pt1-\(label)") { _, _, _ in
        _ = trace.continuation.yield(label)
        return PT1LifecycleEntryView(label)
    }
    api.on("session_start") { [weak api] (event: SessionStartEvent, _: HookContext) in
        trace.add("\(label):session_start:\(event.reason.rawValue)")
        api?.appendEntry("pt1-\(label)", ["label": label])
        let register = didRegisterDiscovery.withLock { registered -> Bool in
            guard !registered else { return false }
            registered = true
            return true
        }
        if register {
            api?.on("resources_discover") { (event: ResourcesDiscoverEvent, _: HookContext) in
                trace.add("\(label):resources_discover:\(event.reason.rawValue)")
                return ResourcesDiscoverResult()
            }
        }
        return nil
    }
    let hook = LoadedHook(path: "<pt1-\(label)>", resolvedPath: "<pt1-\(label)>",
        handlers: api.handlers, currentHandlers: { api.handlers },
        entryRenderers: api.entryRenderers,
        setAppendEntryHandler: { api.setAppendEntryHandler($0) }, isExtension: true)
    let runner = HookRunner([hook], manager.getCwd(), manager, registry)
    let agent = Agent(AgentOptions(initialState: AgentState(systemPrompt: "test", model: model, tools: [])))
    let session = AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager,
        settingsManager: .inMemory(), resourceLoader: PT1LifecycleLoader(),
        hookRunner: runner, modelRegistry: registry,
        reloadExtensionsHook: {
            LoadExtensionsResult(hooks: [LoadedHook(path: "<pt1-\(label)>",
                resolvedPath: "<pt1-\(label)>", handlers: api.handlers,
                currentHandlers: { api.handlers }, entryRenderers: api.entryRenderers,
                setAppendEntryHandler: { api.setAppendEntryHandler($0) }, isExtension: true)])
        }))
    _ = session.subscribe { event in
        if case .entryAppended = event { trace.add("\(label):entry_appended") }
    }
    return session
}

private enum PT1LifecyclePath: String, Sendable {
    case new, resume, fork, clone, `import`, reload

    var startReason: String {
        switch self {
        case .new: "new"
        case .resume, .import: "resume"
        case .fork, .clone: "fork"
        case .reload: "reload"
        }
    }
}

private func pt1WaitForRenderedEntry(_ trace: PT1LifecycleTrace, label: String) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await rendered in trace.rendered where rendered == label { return true }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: .seconds(3))
            return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
    }
}

@MainActor @Suite("PT1 interactive extension lifecycle", .serialized)
struct PT1LifecycleHostTests {
    private func run(_ path: PT1LifecyclePath?) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pt1-lifecycle-\(UUID())")
        let sessions = root.appendingPathComponent("sessions")
        let sources = root.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstManager = SessionManager.create(root.path, sessions.path)
        let userEntry = firstManager.appendMessage(.user(UserMessage(content: .text("fork here"))))
        let target = SessionManager.create(root.path, sessions.path)
        target.appendMessage(.user(UserMessage(content: .text("resume here"))))
        let targetPath = try #require(target.getSessionFile())
        let source = SessionManager.create(root.path, sources.path)
        source.appendMessage(.user(UserMessage(content: .text("import here"))))
        let sourcePath = try #require(source.getSessionFile())

        let trace = PT1LifecycleTrace()
        let first = pt1LifecycleSession(firstManager, label: "first", trace: trace)
        let runtime = AgentSessionRuntime(agentDir: root.path, factory: { args in
            pt1LifecycleSession(args.sessionManager, label: "next", trace: trace)
        }, initialSession: first)
        defer { runtime.dispose() }
        let tui = TUI(terminal: PT1LifecycleTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: first, tui: tui, editor: editor, runtime: runtime)
        tui.start()
        defer { tui.stop() }
        mode.subscribeToAgent()
        await mode.initializeHooksAndCustomTools()
        await first.startExtensions()
        #expect(await pt1WaitForRenderedEntry(trace, label: "first"))
        #expect(trace.take() == ["first:session_start:startup", "first:entry_appended",
                                  "first:resources_discover:startup"])
        #expect(mode.chatContainer.render(width: 80).joined().contains("entry-first"))
        guard let path else { return }
        trace.clear()

        switch path {
        case .new: _ = try await runtime.newSessionRebinding()
        case .resume: await mode.handleResumeSession(targetPath)
        case .fork: _ = try await runtime.forkRebinding(userEntry)
        case .clone: _ = try await runtime.cloneAtLeafRebinding()
        case .import: _ = try await runtime.importFromJsonl(sourcePath)
        case .reload: await mode.handleReloadCommand()
        }

        let label = path == .reload ? "first" : "next"
        #expect(await pt1WaitForRenderedEntry(trace, label: label))
        let discoverReason = path == .reload ? "reload" : "startup"
        #expect(trace.take() == ["\(label):session_start:\(path.startReason)",
                                  "\(label):entry_appended",
                                  "\(label):resources_discover:\(discoverReason)"])
        #expect(mode.chatContainer.render(width: 80).joined().contains("entry-\(label)"))
    }

    @Test("first session emits one session_start, then resources_discover, and displays its entry")
    func firstSession() async throws { try await run(nil) }

    @Test("new session emits one session_start, then resources_discover, and displays its entry")
    func newSession() async throws { try await run(.new) }

    @Test("resume emits one session_start, then resources_discover, and displays its entry")
    func resumeSession() async throws { try await run(.resume) }

    @Test("fork emits one session_start, then resources_discover, and displays its entry")
    func forkSession() async throws { try await run(.fork) }

    @Test("clone emits one session_start, then resources_discover, and displays its entry")
    func cloneSession() async throws { try await run(.clone) }

    @Test("import emits one session_start, then resources_discover, and displays its entry")
    func importSession() async throws { try await run(.import) }

    @Test("reload emits one session_start, then resources_discover, and displays its entry")
    func reloadSession() async throws { try await run(.reload) }

    @Test("awaits extension UI reset before rebinding the replacement")
    func beforeInvalidateResetsExtensionUI() async throws {
        let manager = SessionManager.inMemory("/tmp")
        let trace = PT1LifecycleTrace()
        let first = pt1LifecycleSession(manager, label: "first", trace: trace)
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            pt1LifecycleSession(args.sessionManager, label: "next", trace: trace)
        }, initialSession: first)
        defer { runtime.dispose() }
        let tui = TUI(terminal: PT1LifecycleTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: first, tui: tui, editor: editor, runtime: runtime)
        await mode.initializeHooksAndCustomTools()
        let ui = try #require(first.hookRunner).getUIContext()
        ui.setWorkingIndicator(WorkingIndicatorOptions(frames: ["extension"], intervalMs: 60_000))
        ui.setHiddenThinkingLabel("extension label")
        #expect(mode.workingIndicatorOptions != nil)
        #expect(mode.hiddenThinkingLabel != nil)
        let sawReset = LockedState(false)
        runtime.setRebindSession { [weak mode] next in
            await MainActor.run {
                sawReset.withLock {
                    $0 = mode?.workingIndicatorOptions == nil && mode?.hiddenThinkingLabel == nil
                }
            }
            await mode?.rebindSession(next)
        }
        _ = try await runtime.newSessionRebinding()
        #expect(sawReset.withLock { $0 })
    }
}
