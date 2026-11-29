import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private struct CT1bBashOperations: BashOperations {
    let chunks: [String]
    let result: BashResult

    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        for chunk in chunks { options?.onChunk?(chunk) }
        if result.cancelled {
            options?.signal?.cancel()
            throw CancellationError()
        }
        return result
    }
}

private struct CT1bWaitingBashOperations: BashOperations {
    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        try await Task.sleep(for: .seconds(10))
        return BashResult(output: "", exitCode: 0, cancelled: false, truncated: false)
    }
}

@MainActor @Suite(.serialized) struct CT1bBashTests {
    private func host(_ session: AgentSession) -> InteractiveMode {
        let tui = TUI(terminal: ToolTestTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        return InteractiveMode(session: session, tui: tui, editor: editor)
    }

    private func bashSession(hook: @escaping HookHandler) -> AgentSession {
        let manager = SessionManager.inMemory("/tmp")
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let runner = HookRunner([LoadedHook(path: "<bash-test>", resolvedPath: "<bash-test>",
            handlers: ["user_bash": [hook]], isExtension: true)], "/tmp", manager, registry)
        return t3aSession(manager: manager, registry: registry, runner: runner)
    }

    // bash-execution-width.test.ts:97–107: names the interrupt key and follows a remapped interrupt key.
    @Test(arguments: ["escape", "ctrl+g"])
    func runningHintNamesTheInterruptKey(_ key: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bindings = key == "escape" ? [:] : ["app.interrupt": key]
        try JSONSerialization.data(withJSONObject: bindings).write(to: directory.appendingPathComponent("keybindings.json"))
        let component = BashExecutionComponent(command: "sleep 30", ui: TUI(terminal: ToolTestTerminal()),
            keybindings: KeybindingsManager.load(agentDir: directory.path))
        defer { component.setComplete(exitCode: 0, cancelled: false) }
        #expect(toolTestText(component).contains("Running... (\(key) to cancel)"))
    }

    // v1.7.0 interactive-mode.ts:3565: a second running ! command names app.interrupt and keeps the prompt.
    @Test func secondBashCommandKeepsPromptAndNamesInterrupt() async throws {
        let session = bashSession { _, _ in
            UserBashEventResult(operations: CT1bWaitingBashOperations())
        }
        defer { session.dispose() }
        let tui = TUI(terminal: ToolTestTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor)
        let first = Task { await mode.handleEditorSubmit("!sleep 10") }
        let deadline = ContinuousClock.now + .seconds(5)
        while !toolTestText(mode.chatContainer).contains("Running...") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(toolTestText(mode.chatContainer).contains("Running..."))
        await mode.handleEditorSubmit("!echo again")
        #expect(toolTestText(mode.chatContainer).contains(
            "A bash command is already running. Press escape to cancel it first."))
        #expect(editor.getText() == "!echo again")
        first.cancel()
        await first.value
    }

    // interactive-mode-status.test.ts:252: follows ctrl+o state when rebuilt from the session.
    @Test(arguments: [true, false])
    func rebuiltBashFollowsToolExpansion(_ expanded: Bool) {
        let session = t3aSession()
        defer { session.dispose() }
        let mode = host(session)
        let output = (1...40).map { "line-\($0)" }.joined(separator: "\n")
        let message = BashExecutionMessage(command: "seq 1 40", output: output, exitCode: 0,
            cancelled: false, truncated: false)
        _ = session.sessionManager.appendMessage(makeBashExecutionAgentMessage(message))
        mode.setToolsExpanded(expanded)
        mode.renderInitialMessages()

        let rendered = toolTestText(mode.chatContainer)
        #expect(rendered.contains("line-40"))
        #expect(rendered.contains("line-1\n") == expanded)
        #expect(rendered.contains("to expand") == !expanded)
        #expect(!rendered.contains("Output truncated"))
    }

    // output-file-failures.test.ts:254–282: keeps the output tail when the temp file open or write fails.
    @Test(arguments: ["ENOENT", "ENOSPC"], [true, false])
    func liveAndRebuiltBashShowTheSpillError(_ code: String, extensionResult: Bool) async throws {
        let error = "\(code): output file failure"
        let tail = "2999\n3000"
        let result = BashResult(output: tail, exitCode: 0, cancelled: false, truncated: true, fullOutputError: error)
        let session = bashSession { _, _ in
            if extensionResult { return UserBashEventResult(result: result) }
            return UserBashEventResult(operations: CT1bBashOperations(chunks: [tail], result: result))
        }
        defer { session.dispose() }
        let mode = host(session)
        await mode.handleEditorSubmit("!seq 3000")

        let notice = "Output truncated. Could not save the full output: \(error)"
        let live = toolTestText(mode.chatContainer)
        #expect(live.contains(notice))
        #expect(live.contains("2999\n"))
        let message = try #require(session.agent.state.messages.last)
        guard case .custom(let custom) = message else {
            Issue.record("Expected a stored bash message")
            return
        }
        let stored = try #require(custom.payload?.value as? [String: Any])
        #expect(stored["output"] as? String == tail)
        #expect(stored["fullOutputError"] as? String == error)

        mode.renderInitialMessages()
        let rebuilt = toolTestText(mode.chatContainer)
        #expect(rebuilt.contains(notice))
        #expect(rebuilt.contains("2999\n"))
    }

    // output-file-failures.test.ts:326: still says the output is truncated when an extension gives no path or reason.
    @Test func rebuiltBashWithOldPayloadShowsBareTruncationWarning() {
        let session = t3aSession()
        defer { session.dispose() }
        let mode = host(session)
        _ = session.sessionManager.appendMessage(makeBashExecutionAgentMessage(BashExecutionMessage(
            command: "x", output: "tail", exitCode: 0, cancelled: false, truncated: true)))
        mode.renderInitialMessages()

        let lines = toolTestText(mode.chatContainer).split(separator: "\n")
        #expect(lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Output truncated" })
    }

    // bash-executor-truncation.test.ts:14–43: reports discarded chunks when cancelled is false or true.
    @Test(arguments: [true, false])
    func retainedTailThatFitsStillShowsTheFullOutputPath(_ cancelled: Bool) async throws {
        let first = "error: missing build dependency\n".padding(toLength: 64 * 1024, withPad: "x", startingAt: 0)
        let last = "remaining build output\n".padding(toLength: 44 * 1024, withPad: "y", startingAt: 0)
        let result = try await executeBashWithOperations("cat build.log",
            operations: CT1bBashOperations(chunks: [first, last], result: BashResult(output: first + last,
                exitCode: 0, cancelled: cancelled, truncated: false)), options: BashExecutorOptions(signal: CancellationToken()))
        let path = try #require(result.fullOutputPath)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == first + last)
        #expect(result.output == last)
        #expect(result.cancelled == cancelled)
        #expect(result.truncated)
        #expect(!truncateTail(result.output).truncated)

        let component = BashExecutionComponent(command: "cat build.log", ui: TUI(terminal: ToolTestTerminal()))
        component.appendOutput(result.output)
        component.setComplete(exitCode: result.exitCode, cancelled: result.cancelled, truncated: result.truncated,
            fullOutputPath: result.fullOutputPath, fullOutputError: result.fullOutputError)
        #expect(toolTestText(component, width: 240).contains("Output truncated. Full output: \(path)"))
    }
}
