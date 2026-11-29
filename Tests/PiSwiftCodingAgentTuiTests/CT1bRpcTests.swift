import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private struct CT1bRpcBashOperations: BashOperations {
    let fullOutputError: String?

    func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
        BashResult(output: "tail", exitCode: 0, cancelled: false, truncated: fullOutputError != nil,
            fullOutputError: fullOutputError)
    }
}

@Suite struct CT1bRpcTests {
    private func wireObject(_ dictionary: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: dictionary)
        return try #require(decodeRpcLine(String(decoding: data, as: UTF8.self))).object
    }

    // rpc-mode.ts:579–599: forwards the bash result, including optional fullOutputError.
    @Test(arguments: [nil, "ENOSPC: output file failure"] as [String?])
    func bashResultKeepsOptionalFullOutputError(_ error: String?) async throws {
        let model = t3aModel()
        let settings = SettingsManager.inMemory()
        let session = AgentSession(config: AgentSessionConfig(
            agent: Agent(AgentOptions(initialState: AgentState(systemPrompt: "test", model: model))),
            sessionManager: .inMemory("/tmp"), settingsManager: settings,
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: "/tmp", settingsManager: settings)),
            modelRegistry: ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false),
            bashOperations: CT1bRpcBashOperations(fullOutputError: error)))
        defer { session.dispose() }

        let response = try await handleRpcCommand("bash", ["command": "fixture"], session, RpcOutput(write: { _ in }))
        let wire = try wireObject(response)
        #expect(wire["success"] as? Bool == true)
        let rawResult = try #require(wire["data"] as? [String: Any])
        let result = decodeBashResult(rawResult)
        #expect(result.output == "tail")
        #expect(result.fullOutputPath == nil)
        #expect(result.fullOutputError == error)
        #expect(result.truncated == (error != nil))
        #expect(rawResult["full_output_error"] == nil)
        #expect(rawResult.keys.contains("fullOutputError") == (error != nil))
    }

    // usage-totals.test.ts:24–34 preserves image output and provider cost. RPC must preserve both too.
    @Test(arguments: [true, false, nil] as [Bool?])
    func usageFieldsRoundTripAcrossRpcEventShapes(_ totalFromProvider: Bool?) throws {
        let usage = Usage(input: 13, output: 7, cacheRead: 5, cacheWrite: 3,
            cacheWrite1h: totalFromProvider.map { _ in 1 }, reasoning: totalFromProvider.map { _ in 0 },
            imageOutput: totalFromProvider.map { _ in 2 }, totalTokens: 28,
            cost: UsageCost(total: 0.7, totalFromProvider: totalFromProvider))

        let update = try wireObject(["type": "message_update", "usage": usageToJSONObject(usage)])
        let messageEnd = encodeSessionEvent(.agent(.messageEnd(message: .toolResult(ToolResultMessage(
            toolCallId: "call", toolName: "fixture", content: [], usage: usage, isError: false, timestamp: 123)))))
        let message = try #require(messageEnd["message"] as? [String: Any])
        let turn = try wireObject(["type": "turn_end", "toolResults": [message]])
        let toolResult: [String: Any] = ["content": [[String: Any]](), "usage": usageToJSONObject(usage)]
        let toolEnd: [String: Any] = ["type": "tool_execution_end", "toolCallId": "call", "toolName": "fixture",
            "result": toolResult, "isError": false]
        let toolUpdate: [String: Any] = ["type": "tool_execution_update", "toolCallId": "call", "toolName": "fixture",
            "partialResult": toolResult]
        let assistantEnd = encodeSessionEvent(.agent(.messageEnd(message: .assistant(t3aAssistant(usage: usage)))))
        let assistant = decodeAgentEvent(try wireObject(assistantEnd))?.message
        guard case .assistant(let assistantMessage) = assistant else {
            Issue.record("Expected an assistant message")
            return
        }

        for result in [decodeAgentEvent(update)?.usage, decodeAgentEvent(turn)?.toolResults?.first?.usage,
                       decodeAgentEvent(try wireObject(toolEnd))?.result?.usage,
                       decodeAgentEvent(try wireObject(toolUpdate))?.partialResult?.usage, assistantMessage.usage] {
            let decoded = try #require(result)
            #expect(decoded.cacheWrite1h == usage.cacheWrite1h)
            #expect(decoded.reasoning == usage.reasoning)
            #expect(decoded.imageOutput == usage.imageOutput)
            #expect(decoded.totalTokens == 28)
            #expect(decoded.cost.total == 0.7)
            #expect(decoded.cost.totalFromProvider == totalFromProvider)
        }
    }

    // model-schema.ts:69, compat-schema.ts:269, 543, 573: preserve changed model settings.
    @Test func changedModelFieldsRoundTripAcrossRpc() async throws {
        let model = Model(id: "fixture", name: "Fixture", api: .openAIResponses, provider: "test",
            baseUrl: "https://example.invalid", reasoning: true, input: [.text],
            cost: ModelCost(input: 1, output: 2, cacheRead: 3, cacheWrite: 4, imageOutput: 5),
            contextWindow: 1000, maxTokens: 100,
            compat: OpenAICompat(thinkingFormat: .antLing, supportsStrictMode: true, supportsReasoningReplay: false))
        let session = t3aSession(model: model)
        defer { session.dispose() }
        let response = try await handleRpcCommand("get_state", [:], session, RpcOutput(write: { _ in }))
        let wire = try wireObject(response)
        let data = try #require(wire["data"] as? [String: Any])
        let rawModel = try #require(data["model"] as? [String: Any])
        let decoded = try #require(decodeModel(rawModel))
        #expect(decoded.cost.imageOutput == 5)
        #expect(decoded.compat?.thinkingFormat == .antLing)
        #expect(decoded.compat?.supportsStrictMode == true)
        #expect(decoded.compat?.supportsReasoningReplay == false)
    }
}
