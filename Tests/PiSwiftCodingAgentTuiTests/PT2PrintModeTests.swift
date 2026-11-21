import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private struct PT2PrintCapture: Sendable {
    let stdout = LockedState("")
    let stderr = LockedState("")

    var output: PrintModeOutput {
        PrintModeOutput(writeString: { text in stdout.withLock { $0 += text } },
            writeError: { text in stderr.withLock { $0 += text } }, flush: {})
    }

    func jsonLines() throws -> [[String: Any]] {
        try stdout.withLock { $0 }.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
}

private func pt2PrintSession(
    _ manager: SessionManager,
    diagnostics: [ResourceDiagnostic] = [],
    eventBus: any EventBus = EventBusImpl(),
    extensionFactory: @escaping @Sendable (HookAPI) -> Void
) throws -> AgentSession {
    let cwd = manager.getCwd()
    let hook = try #require(ExtensionLoader.load(InlineExtension(name: "pt2-print", factory: extensionFactory),
        cwd: cwd, eventBus: eventBus).hook)
    let settings = SettingsManager.inMemory()
    let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
    let agent = Agent(AgentOptions(initialState: AgentState(systemPrompt: "test", model: t3aModel(), thinkingLevel: .off)))
    return AgentSession(config: AgentSessionConfig(agent: agent, sessionManager: manager, settingsManager: settings,
        resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: cwd, settingsManager: settings)),
        hookRunner: HookRunner([hook], cwd, manager, registry), modelRegistry: registry, diagnostics: diagnostics))
}

private final class PT2PrintEventBus: EventBus, Sendable {
    private let handlers = LockedState<[String: [UUID: EventBusHandler]]>([:])

    func on(_ channel: String, _ handler: @escaping EventBusHandler) -> @Sendable () -> Void {
        let id = UUID()
        handlers.withLock { $0[channel, default: [:]][id] = handler }
        return { [weak self] in self?.handlers.withLock { $0[channel]?[id] = nil } }
    }

    func emit(_ channel: String, _ data: (any Sendable)?) {
        Task { await deliver(channel, data) }
    }

    func deliver(_ channel: String, _ data: (any Sendable)? = nil) async {
        let current = handlers.withLock { Array(($0[channel] ?? [:]).values) }
        for handler in current {
            do { try await handler(data) }
            catch { Issue.record("The tracked extension handler passed its error to the base event bus: \(error)") }
        }
    }
}

private struct PT2PrintEventFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@Suite struct PT2PrintModeTests {
    // print-mode-session-start-events.test.ts
    @Test("streams entries appended by session_start at startup and after ctx.newSession()")
    func streamsEntriesAppendedBySessionStart() async throws {
        let install: @Sendable (HookAPI) -> Void = { api in
            api.on("session_start") { (event: SessionStartEvent, _) in
                api.appendEntry("start-marker", ["reason": event.reason.rawValue])
                return nil
            }
            api.registerCommand("renew") { _, context in
                let result = await context.newSession(nil)
                #expect(!result.cancelled)
            }
        }
        let session = try pt2PrintSession(.inMemory("/tmp"), extensionFactory: install)
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            try pt2PrintSession(args.sessionManager, extensionFactory: install)
        }, initialSession: session)
        defer { runtime.dispose() }

        let capture = PT2PrintCapture()
        let status = try await runPrintMode(session, .json, ["/renew"], runtime: runtime, output: capture.output)
        #expect(status == 0)
        let lines = try capture.jsonLines()
        #expect(lines.map { $0["type"] as? String } == ["session", "entry_appended", "entry_appended"])
        let markers = lines.compactMap { line -> String? in
            guard let entry = line["entry"] as? [String: Any], entry["customType"] as? String == "start-marker" else {
                return nil
            }
            return (entry["data"] as? [String: Any])?["reason"] as? String
        }
        #expect(markers == ["startup", "new"])
        #expect(capture.stderr.withLock { $0 }.isEmpty)
    }

    @Test func newSessionSetupIsVisibleToStartHandler() async throws {
        let install: @Sendable (HookAPI) -> Void = { api in
            api.on("session_start") { (event: SessionStartEvent, context: HookContext) in
                let setupEntries = context.sessionManager.getEntries().filter {
                    if case .custom(let entry) = $0 { return entry.customType == "setup-marker" }
                    return false
                }
                #expect(setupEntries.count == (event.reason == .new ? 1 : 0))
                api.appendEntry("start-marker", ["reason": event.reason.rawValue, "setupEntries": setupEntries.count])
                return nil
            }
            api.registerCommand("renew") { _, context in
                let result = await context.newSession(HookNewSessionOptions(setup: { manager in
                    manager.appendCustomEntry("setup-marker", ["value": "ready"])
                }))
                #expect(!result.cancelled)
            }
        }
        let session = try pt2PrintSession(.inMemory("/tmp"), extensionFactory: install)
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            try pt2PrintSession(args.sessionManager, extensionFactory: install)
        }, initialSession: session)
        defer { runtime.dispose() }

        let capture = PT2PrintCapture()
        let status = try await runPrintMode(session, .json, ["/renew"], runtime: runtime, output: capture.output)
        #expect(status == 0)
        let lines = try capture.jsonLines()
        #expect(lines.map { $0["type"] as? String } == ["session", "entry_appended", "entry_appended"])
        let counts = lines.compactMap { line in
            let entry = line["entry"] as? [String: Any]
            return (entry?["data"] as? [String: Any])?["setupEntries"] as? Int
        }
        #expect(counts == [0, 1])
        #expect(capture.stderr.withLock { $0 }.isEmpty)
    }

    // rpc-replacement-diagnostics.test.ts has an RPC case. Run the corresponding print and JSON cases.
    @Test("writes a diagnostic that first appears on new_session to stderr once", arguments: [Mode.text, .json])
    func writesNewSessionDiagnosticOnce(_ mode: Mode) async throws {
        let startup = ResourceDiagnostic(type: "info", message: "Initial diagnostic")
        let replacement = ResourceDiagnostic(type: "warning", message: "No models match pattern \"github-copilot/missing-model\"")
        let install: @Sendable (HookAPI) -> Void = { api in
            api.registerCommand("renew") { _, context in
                let result = await context.newSession(nil)
                #expect(!result.cancelled)
            }
        }
        let session = try pt2PrintSession(.inMemory("/tmp"), diagnostics: [startup], extensionFactory: install)
        let replacements = LockedState(0)
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            let number = replacements.withLock { count in
                count += 1
                return count
            }
            let diagnostics = number == 1 ? [startup] : [startup, replacement]
            return try pt2PrintSession(args.sessionManager, diagnostics: diagnostics, extensionFactory: install)
        }, initialSession: session)
        defer { runtime.dispose() }

        let capture = PT2PrintCapture()
        let status = try await runPrintMode(session, mode, ["/renew", "/renew", "/renew"], runtime: runtime, output: capture.output)
        #expect(status == 0)
        #expect(replacements.withLock { $0 } == 3)
        #expect(capture.stderr.withLock { $0 } == "Initial diagnostic\nWarning: \(replacement.message)\n")
        let lines = try capture.jsonLines()
        #expect(lines.map { $0["type"] as? String } == (mode == .json ? ["session"] : []))
    }

    // 11264-pi-events-handler-errors.test.ts checks the listener. This checks the mode's stderr writer.
    @Test("reports a throwing handler to the extension error listener instead of stderr", arguments: [Mode.text, .json])
    func usesExtensionErrorFormatting(_ mode: Mode) async throws {
        let bus = PT2PrintEventBus()
        let session = try pt2PrintSession(.inMemory("/tmp"), eventBus: bus) { api in
            api.events.on("test:boom") { _ in throw PT2PrintEventFailure(message: "handler failed") }
            api.on("session_start") { (_: SessionStartEvent, _) in
                await bus.deliver("test:boom")
                return nil
            }
        }
        defer { session.dispose() }

        let capture = PT2PrintCapture()
        let status = try await runPrintMode(session, mode, [], output: capture.output)
        #expect(status == 0)
        #expect(capture.stderr.withLock { $0 } == "Extension error (<inline:pt2-print>): handler failed\n")
        let lines = try capture.jsonLines()
        #expect(lines.map { $0["type"] as? String } == (mode == .json ? ["session"] : []))
    }

    @Test("drops an error from a handler that fails after its session was disposed", .timeLimit(.minutes(1)),
        arguments: [Mode.text, .json])
    func dropsLateErrorAfterReplacement(_ mode: Mode) async throws {
        let bus = PT2PrintEventBus()
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let session = try pt2PrintSession(.inMemory("/tmp"), eventBus: bus) { api in
            api.events.on("test:late") { _ in
                enter.yield()
                var iterator = released.makeAsyncIterator()
                _ = await iterator.next()
                throw PT2PrintEventFailure(message: "late failure")
            }
            api.registerCommand("renew") { _, context in
                async let delivered: Void = bus.deliver("test:late")
                var iterator = entered.makeAsyncIterator()
                _ = await iterator.next()
                let result = await context.newSession(nil)
                #expect(!result.cancelled)
                release.yield()
                await delivered
            }
        }
        let runtime = AgentSessionRuntime(agentDir: "/tmp", factory: { args in
            try pt2PrintSession(args.sessionManager, extensionFactory: { _ in })
        }, initialSession: session)
        defer { runtime.dispose() }

        let capture = PT2PrintCapture()
        let status = try await runPrintMode(session, mode, ["/renew"], runtime: runtime, output: capture.output)
        #expect(status == 0)
        #expect(runtime.session !== session)
        #expect(capture.stderr.withLock { $0 }.isEmpty)
        let lines = try capture.jsonLines()
        #expect(lines.map { $0["type"] as? String } == (mode == .json ? ["session"] : []))
    }

    @Test func diagnosticColorsMatchTaggedStderrWriter() {
        var lines: [String] = []
        writeDiagnosticsToStderr([
            ResourceDiagnostic(type: "error", message: "broken"),
            ResourceDiagnostic(type: "warning", message: "check"),
            ResourceDiagnostic(type: "info", message: "ready"),
        ], useColor: true, write: { lines.append($0) })
        #expect(lines == ["\u{1B}[31mError: broken\u{1B}[39m\n", "\u{1B}[33mWarning: check\u{1B}[39m\n",
            "\u{1B}[2mready\u{1B}[22m\n"])
    }
}
