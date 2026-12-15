import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private final class BugFlowTerminal: Terminal {
    var columns = 100
    var rows = 30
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

private final class BugCrashResourceLoader: ResourceLoader {
    func getExtensions() -> ExtensionsResult { ExtensionsResult(paths: ["/tmp/pi-extension.dylib"], diagnostics: []) }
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

@MainActor
private func waitForBugComponent<T: Component>(_ type: T.Type, in container: Container) async throws -> T {
    for _ in 0..<100 {
        if let component = container.children.first as? T { return component }
        await Task.yield()
    }
    throw BugReportFlowError.summaryFailed("Bug report dialog did not appear")
}

@MainActor
@Suite struct BugReportFlowTests {
    @Test func summaryConversationKeepsRecentMessagesWithinBudget() {
        let messages: [AgentMessage] = [
            .user(UserMessage(content: .text(String(repeating: "old ", count: 100)))),
            .user(UserMessage(content: .text("recent failure")))
        ]
        let conversation = bugReportSummaryConversation(messages, contextWindow: 100)
        #expect(conversation.contains("recent failure"))
        #expect(!conversation.contains("old old"))
        #expect(conversation.contains("Only the last 1 of 2 messages"))
    }

    // v1.7.0 interactive-mode.ts:2379–2385: use /bug to send a report to the developers.
    @Test func assistantErrorShowsCurrentBugHintOnce() async throws {
        let session = t3aSession()
        defer { session.dispose() }
        let tui = TUI(terminal: BugFlowTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor)
        var message = t3aAssistant()
        message.stopReason = .error
        message.errorMessage = "Unexpected internal state"
        mode.handleAgentEvent(.messageEnd(message: .assistant(message)))
        mode.handleAgentEvent(.messageEnd(message: .assistant(message)))

        let hint = "If this looks like a pi bug, use /bug to send a report to the developers."
        let deadline = ContinuousClock.now + .seconds(10)
        while !mode.chatContainer.render(width: 100).joined(separator: "\n").contains(hint)
            && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let output = mode.chatContainer.render(width: 100).joined(separator: "\n")
        #expect(output.components(separatedBy: hint).count == 2)
    }

    @Test func localZipKeepsMultilineDescriptionAndShareEntry() async throws {
        initTheme("dark")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-bug-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = SessionManager.inMemory(directory.path)
        _ = manager.appendMessage(.user(UserMessage(content: .text("The command failed"))))
        let settings = SettingsManager.inMemory()
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        let session = AgentSession(config: AgentSessionConfig(
            agent: Agent(AgentOptions(initialState: AgentState(systemPrompt: "Test prompt", model: model, tools: []))),
            sessionManager: manager, settingsManager: settings,
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: directory.path, settingsManager: settings)),
            modelRegistry: ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        ))
        defer { session.dispose() }
        let tui = TUI(terminal: BugFlowTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let container = Container()
        container.addChild(editor)
        var statuses: [String] = []
        var errors: [String] = []
        let flow = BugReportUI(session: session, tui: tui, editorContainer: container, editor: editor,
                               showStatus: { statuses.append($0) }, showError: { errors.append($0) },
                               exportDirectory: directory.path, crashLog: CrashLog(path: directory.appendingPathComponent("crashes.json").path))
        let task = Task { await flow.run(initialHint: "first line\nsecond line") }
        let description = try await waitForBugComponent(HookEditorComponent.self, in: container)
        #expect(description.render(width: 100).joined(separator: "\n").contains("first line"))
        description.handleInput("\u{001B}[13;5u")
        let consent = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        #expect(consent.render(width: 100).joined(separator: "\n").contains("The transcript contains"))
        consent.handleInput("\r")
        let delivery = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        // First item is "Upload Report"; arrow down selects "Export as Zip".
        delivery.handleInput("\u{001B}[B")
        delivery.handleInput("\r")
        await task.value
        #expect(errors.isEmpty)
        #expect(statuses.last?.contains("Bug report exported to:") == true)
        let archives = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "zip" }
        #expect(archives.count == 1)
        let archive = try String(decoding: Data(contentsOf: #require(archives.first)), as: UTF8.self)
        #expect(archive.contains("first line\\nsecond line"))
        #expect(archive.contains("session.jsonl"))
        #expect(archive.contains("pi.share"))
        #expect(manager.getEntries().contains { entry in
            if case .custom(let custom) = entry { return custom.customType == BUG_REPORT_CUSTOM_ENTRY_TYPE }
            return false
        })
        #expect(container.children.first === editor)
    }

    @Test func crashNoticeIsShownOnceWithExtensionAttribution() throws {
        initTheme("dark")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-crash-notice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = CrashLog(path: directory.appendingPathComponent("crashes.json").path)
        struct TestCrash: Error {}
        log.append(kind: .uncaughtException, error: TestCrash(), stack: "stack\nframe /tmp/pi-extension.dylib symbol", cwd: directory.path, version: "test")
        let session = AgentSession(config: AgentSessionConfig(
            agent: Agent(), sessionManager: SessionManager.inMemory(directory.path),
            settingsManager: .inMemory(), resourceLoader: BugCrashResourceLoader(),
            modelRegistry: ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        ))
        defer { session.dispose() }
        let mode = InteractiveMode(session: session, version: "test")
        mode.crashLog = log
        mode.announceSavedCrashIfNeeded()
        let first = mode.chatContainer.render(width: 120).joined(separator: "\n")
        #expect(first.contains("Pi crashed during the previous session"))
        #expect(first.contains("pi-extension.dylib"))
        let count = mode.chatContainer.children.count
        mode.announceSavedCrashIfNeeded()
        #expect(mode.chatContainer.children.count == count)
    }

    @Test func uploadBugReportSendsToRadiusAndRecordsUploadDelivery() async throws {
        initTheme("dark")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-bug-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = SessionManager.inMemory(directory.path)
        _ = manager.appendMessage(.user(UserMessage(content: .text("Need help"))))
        let settings = SettingsManager.inMemory()
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        let session = AgentSession(config: AgentSessionConfig(
            agent: Agent(AgentOptions(initialState: AgentState(systemPrompt: "Test", model: model, tools: []))),
            sessionManager: manager, settingsManager: settings,
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: directory.path, settingsManager: settings)),
            modelRegistry: ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        ))
        defer { session.dispose() }
        let tui = TUI(terminal: BugFlowTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let container = Container()
        container.addChild(editor)
        var statuses: [String] = []
        var errors: [String] = []
        let capturedToken = LockedState<String?>(nil)
        let flow = BugReportUI(
            session: session, tui: tui, editorContainer: container, editor: editor,
            showStatus: { statuses.append($0) }, showError: { errors.append($0) },
            exportDirectory: directory.path,
            crashLog: CrashLog(path: directory.appendingPathComponent("crashes.json").path),
            dependencies: BugReportDependencies(
                resolveRadiusToken: { _ in "rad-bug-token" },
                upload: { _, token, _ in
                    capturedToken.withLock { $0 = token }
                    return "br_uploaded_99"
                },
                isOffline: { false }
            )
        )
        let task = Task { await flow.run(initialHint: "Crash on submit") }
        let description = try await waitForBugComponent(HookEditorComponent.self, in: container)
        description.handleInput("\u{001B}[13;5u")
        let consent = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        consent.handleInput("\r")
        let delivery = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        // First item is "Upload Report".
        delivery.handleInput("\r")
        await task.value
        #expect(errors.isEmpty)
        #expect(capturedToken.withLock { $0 } == "rad-bug-token")
        #expect(statuses.last == "Bug report uploaded. Report ID: br_uploaded_99")
        let recorded = manager.getEntries().compactMap { entry -> [String: Any]? in
            guard case .custom(let custom) = entry, custom.customType == BUG_REPORT_CUSTOM_ENTRY_TYPE else { return nil }
            return custom.data?.value as? [String: Any]
        }.last
        #expect(recorded?["delivery"] as? String == "upload")
    }

    @Test func uploadFailureOffersFallbackToZipExport() async throws {
        initTheme("dark")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-bug-fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = SessionManager.inMemory(directory.path)
        let settings = SettingsManager.inMemory()
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        let session = AgentSession(config: AgentSessionConfig(
            agent: Agent(AgentOptions(initialState: AgentState(systemPrompt: "Test", model: model, tools: []))),
            sessionManager: manager, settingsManager: settings,
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: directory.path, settingsManager: settings)),
            modelRegistry: ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        ))
        defer { session.dispose() }
        let tui = TUI(terminal: BugFlowTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let container = Container()
        container.addChild(editor)
        var statuses: [String] = []
        let flow = BugReportUI(
            session: session, tui: tui, editorContainer: container, editor: editor,
            showStatus: { statuses.append($0) }, showError: { _ in },
            exportDirectory: directory.path,
            crashLog: CrashLog(path: directory.appendingPathComponent("crashes.json").path),
            dependencies: BugReportDependencies(
                resolveRadiusToken: { _ in nil },
                upload: { _, _, _ in throw BugReportUploadError.failed("503 unavailable") },
                isOffline: { false }
            )
        )
        let task = Task { await flow.run(initialHint: "Failed upload") }
        let description = try await waitForBugComponent(HookEditorComponent.self, in: container)
        description.handleInput("\u{001B}[13;5u")
        let consent = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        consent.handleInput("\r")
        let delivery = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        delivery.handleInput("\r") // Upload Report
        let fallback = try await waitForBugComponent(HookSelectorComponent.self, in: container)
        #expect(fallback.render(width: 100).joined(separator: "\n").contains("Upload failed"))
        fallback.handleInput("\r") // Export as Zip
        await task.value
        #expect(statuses.last?.contains("Bug report exported to:") == true)
    }
}
