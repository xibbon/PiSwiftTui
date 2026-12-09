import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor
private final class UsageFooterDisplay: RenderRequesting {
    let footer: FooterComponent
    var text = ""

    init(_ session: AgentSession) {
        footer = FooterComponent(session: session, footerData: T3aFooterData())
    }

    func requestRender() {
        text = toolTestText(footer)
    }
}

private func extensionUsageSession(_ manager: SessionManager) throws -> AgentSession {
    let billing = InlineExtension(name: "billing") { api in
        api.on("session_start") { [weak api] (_: SessionStartEvent, _: HookContext) in
            let usage = Usage(input: 10, output: 20, cacheRead: 30, cacheWrite: 40,
                cacheWrite1h: 6, reasoning: 3, imageOutput: 2, totalTokens: 100,
                cost: UsageCost(input: 0.1, output: 0.2, cacheRead: 0.3, cacheWrite: 0.4,
                                total: 1, totalFromProvider: true))
            try #require(api).appendUsage(UsageRecord(kind: "subagent", provider: "subagent-provider",
                model: "subagent-model", usage: usage, note: "Review"))
            return nil
        }
    }
    let loaded = ExtensionLoader.load(billing, cwd: manager.getCwd(), eventBus: createEventBus())
    let hook = try #require(loaded.hook)
    let registry = ModelRegistry(.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
    let runner = HookRunner([hook], manager.getCwd(), manager, registry)
    return t3aSession(manager: manager, registry: registry, runner: runner)
}

@Suite struct ExtensionUsageHostTests {
    @MainActor @Test func redrawsFooterForExtensionUsage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let manager = SessionManager.create(dir.path, dir.path)
        try manager.appendMessageChecked(.user(UserMessage(content: .text("Original message"))))
        let session = try extensionUsageSession(manager)
        defer { session.dispose() }
        session.settingsManager.setNotice(.cacheWarming, shown: true)
        let mode = InteractiveMode(session: session, version: "test")
        mode.subscribeToAgent()
        defer { mode.unsubscribeFromAgent() }
        await mode.initializeHooksAndCustomTools()
        let transcript = toolTestText(mode.chatContainer)
        let display = UsageFooterDisplay(session)
        mode.ui = display
        display.requestRender()
        let before = display.text

        await session.startExtensions()
        let deadline = ContinuousClock.now + .seconds(3)
        while display.text == before && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(display.text.contains("↑10 ↓20 R30 W40 $1.000"))
        #expect(toolTestText(mode.chatContainer) == transcript)

        let path = try #require(manager.getSessionFile())
        let reopened = t3aSession(manager: try SessionManager.openValidated(path, dir.path))
        defer { reopened.dispose() }
        reopened.settingsManager.setNotice(.cacheWarming, shown: true)
        let tui = TUI(terminal: ToolTestTerminal())
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let replay = InteractiveMode(session: reopened, tui: tui, editor: editor)
        replay.renderInitialMessages()
        let replayText = toolTestText(replay.chatContainer)
        #expect(replayText.contains("Original message"))
        #expect(!replayText.contains("Review"))
        #expect(!replayText.contains("Cache warmed"))
        let savedFooter = UsageFooterDisplay(reopened)
        savedFooter.requestRender()
        #expect(savedFooter.text.contains("↑10 ↓20 R30 W40 $1.000"))
    }

    @Test func readsUsageFromRpcSession() async throws {
        let manager = SessionManager.inMemory("/tmp")
        manager.appendMessage(.user(UserMessage(content: .text("Original message"))))
        let session = try extensionUsageSession(manager)
        defer { session.dispose() }
        let parent = try #require(manager.getLeafId())
        let lines = LockedState<[String]>([])
        let output = RpcOutput(writeLine: { line in lines.withLock { $0.append(line) } },
            writeError: { Issue.record("RPC error: \($0)") }, useColor: false)
        await runRpcMode(session, output: output, readInputLine: { nil })

        let records = lines.withLock { $0 }
        #expect(records.count == 1)
        let line = try #require(records.first)
        let wire = try #require(decodeRpcLine(line))
        let event = decodeRpcEvent(wire.object, ordered: wire.ordered)
        guard case .usage(let entry) = event.appendedEntry else {
            Issue.record("Expected a usage entry from the extension.")
            return
        }
        #expect(entry.id == manager.getLeafId())
        #expect(entry.parentId == parent)
        #expect(entry.timestamp == manager.getLeafEntry()?.timestamp)
        #expect(entry.kind == "subagent")
        #expect(entry.provider == "subagent-provider")
        #expect(entry.model == "subagent-model")
        #expect(entry.note == "Review")
        #expect(entry.usage.input == 10)
        #expect(entry.usage.output == 20)
        #expect(entry.usage.cacheRead == 30)
        #expect(entry.usage.cacheWrite == 40)
        #expect(entry.usage.cacheWrite1h == 6)
        #expect(entry.usage.reasoning == 3)
        #expect(entry.usage.imageOutput == 2)
        #expect(entry.usage.totalTokens == 100)
        #expect(entry.usage.cost.input == 0.1)
        #expect(entry.usage.cost.output == 0.2)
        #expect(entry.usage.cost.cacheRead == 0.3)
        #expect(entry.usage.cost.cacheWrite == 0.4)
        #expect(entry.usage.cost.total == 1)
        #expect(entry.usage.cost.totalFromProvider == true)
        guard case .unknown(let raw) = event else {
            Issue.record("Expected the original RPC event.")
            return
        }
        #expect(raw == wire.object.mapValues(AnyCodable.init))
    }

    @Test func preservesUnknownRpcEventsAndEntryTypes() {
        let payload = ["type": "future_entry", "value": "preserved"]
        let appended = decodeRpcEvent(["type": "entry_appended", "entry": payload])
        guard case .other(let entry) = appended.appendedEntry else {
            Issue.record("Expected the complete entry.")
            return
        }
        #expect(entry == payload.mapValues(AnyCodable.init))

        let future: [String: Any] = ["type": "future_event", "entry": payload]
        let event = decodeRpcEvent(future)
        #expect(event.appendedEntry == nil)
        guard case .unknown(let raw) = event else {
            Issue.record("Expected an unknown event.")
            return
        }
        #expect(raw == future.mapValues(AnyCodable.init))
    }
}
