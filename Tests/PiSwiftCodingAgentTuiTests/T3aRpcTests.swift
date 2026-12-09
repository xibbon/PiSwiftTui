import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

// rpc-prompt-response-semantics.test.ts and modes/rpc/rpc-client.ts, v0.99.1.
@Suite struct T3aRpcTests {
    private func interceptedSession(_ handler: @escaping HookHandler) -> AgentSession {
        let manager = SessionManager.inMemory("/tmp")
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let runner = HookRunner([LoadedHook(path: "<t3a>", resolvedPath: "<t3a>", handlers: ["input": [handler]], isExtension: true)], "/tmp", manager, registry)
        return t3aSession(manager: manager, registry: registry, runner: runner)
    }

    @Test func promptReturnsStartedOnceAndLateFailureHasNoSecondResponse() async throws {
        let session = t3aSession()
        defer { session.dispose() }
        session.agent.streamFn = { model, _, _ in
            let stream = AssistantMessageEventStream()
            var message = t3aAssistant(model)
            message.stopReason = .error
            message.errorMessage = "late failure"
            stream.push(.error(reason: .error, error: message))
            stream.end(message)
            return stream
        }
        let responses = LockedState<[[String: AnyCodable]]>([])
        await dispatchRpcCommand("prompt", ["id": "start", "message": "hello"], session,
            RpcOutput(write: { response in responses.withLock { $0.append(response.mapValues(AnyCodable.init)) } }))
        await session.waitForIdle()
        let sent = responses.withLock { $0 }
        #expect(sent.count == 1)
        #expect(sent.first?["success"]?.value as? Bool == true)
        #expect((sent.first?["data"]?.value as? [String: String]) == ["disposition": "started"])
    }

    @Test func inputHandledPromptStartsNoRunAndHasRpcSource() async throws {
        let inputs = LockedState<[InputEvent]>([])
        let session = interceptedSession { event, _ in
            if let input = event as? InputEvent { inputs.withLock { $0.append(input) } }
            return InputEventResult.handled
        }
        defer { session.dispose() }
        let response = try await handleRpcCommand("prompt", ["message": "A", "streamingBehavior": "followUp"], session, RpcOutput(write: { _ in }))
        #expect((response["data"] as? [String: String]) == ["disposition": "handled"])
        #expect(!session.isStreaming)
        #expect(inputs.withLock { $0.first?.source } == .rpc)
        #expect(inputs.withLock { $0.first?.streamingBehavior } == nil)
    }

    @Test func preflightFailureHasNoSuccessResponse() async {
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let session = t3aSession(registry: registry)
        defer { session.dispose() }
        let responses = LockedState<[[String: AnyCodable]]>([])
        await dispatchRpcCommand("prompt", ["id": "preflight", "message": "no credentials"], session,
            RpcOutput(write: { response in responses.withLock { $0.append(response.mapValues(AnyCodable.init)) } }))
        let sent = responses.withLock { $0 }
        #expect(sent.count == 1)
        #expect(sent.first?["id"]?.value as? String == "preflight")
        #expect(sent.first?["success"]?.value as? Bool == false)
        #expect((sent.first?["error"]?.value as? String)?.contains("API key") == true)
        #expect(!session.isStreaming)
    }

    // #9803: A is consumed while the handler independently queues B.
    @Test func handledInputKeepsIndependentQueuedMessage() async throws {
        for command in ["steer", "follow_up"] {
            let box = LockedState<AgentSession?>(nil)
            let session = interceptedSession { event, _ in
                guard let input = event as? InputEvent, input.text == "A" else { return InputEventResult.continue }
                if command == "steer" { box.withLock { $0 }?.steer("B") }
                else { box.withLock { $0 }?.followUp("B") }
                return InputEventResult.handled
            }
            box.withLock { $0 = session }
            defer { session.dispose(); box.withLock { $0 = nil } }
            let streams = LockedState<AssistantMessageEventStream?>(nil)
            session.modelRegistry.authStorage.setRuntimeApiKey("test", "test")
            session.agent.streamFn = { _, _, _ in
                let stream = AssistantMessageEventStream()
                streams.withLock { $0 = stream }
                return stream
            }
            _ = try await handleRpcCommand("prompt", ["message": "start"], session, RpcOutput(write: { _ in }))
            for _ in 0..<100 where streams.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(5)) }
            let stream = try #require(streams.withLock { $0 })
            let responses = LockedState<[[String: AnyCodable]]>([])
            await dispatchRpcCommand(command, ["id": "A", "message": "A"], session,
                RpcOutput(write: { response in responses.withLock { $0.append(response.mapValues(AnyCodable.init)) } }))
            let sent = responses.withLock { $0 }
            #expect(sent.count == 1)
            #expect(sent.first?["id"]?.value as? String == "A")
            #expect((sent.first?["data"]?.value as? [String: String]) == ["disposition": "handled"])
            let queue = session.clearQueue()
            #expect(command == "steer" ? queue.steering == ["B"] : queue.followUp == ["B"])
            let message = t3aAssistant()
            stream.push(.done(reason: .stop, message: message))
            stream.end(message)
            await session.waitForIdle()
        }
    }

    @Test func steerAndFollowUpReturnHandledOrTransformedQueued() async throws {
        for command in ["steer", "follow_up"] {
            let session = interceptedSession { event, _ in
                guard let input = event as? InputEvent else { return nil }
                return input.text == "A" ? InputEventResult.handled : InputEventResult.transform(text: "B")
            }
            defer { session.dispose() }
            let handled = try await handleRpcCommand(command, ["message": "A"], session, RpcOutput(write: { _ in }))
            #expect((handled["data"] as? [String: String]) == ["disposition": "handled"])
            let queued = try await handleRpcCommand(command, ["message": "transform"], session, RpcOutput(write: { _ in }))
            #expect((queued["data"] as? [String: String]) == ["disposition": "queued"])
            let queue = session.clearQueue()
            #expect(command == "steer" ? queue.steering == ["B"] : queue.followUp == ["B"])
        }
    }

    @Test func streamingPromptForwardsFollowUpAndReturnsQueued() async throws {
        let session = t3aSession()
        defer { session.dispose() }
        let activeStream = LockedState<AssistantMessageEventStream?>(nil)
        session.agent.streamFn = { _, _, _ in
            let stream = AssistantMessageEventStream()
            activeStream.withLock { $0 = stream }
            return stream
        }
        let output = RpcOutput(write: { _ in })
        let first = try await handleRpcCommand("prompt", ["message": "first"], session, output)
        #expect((first["data"] as? [String: String])?["disposition"] == "started")
        for _ in 0..<100 where !session.isStreaming { try await Task.sleep(for: .milliseconds(5)) }
        #expect(session.isStreaming)
        for _ in 0..<100 where activeStream.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(5)) }
        let stream = try #require(activeStream.withLock { $0 })
        let queued = try await handleRpcCommand("prompt", ["message": "later", "streamingBehavior": "followUp"], session, output)
        #expect((queued["data"] as? [String: String]) == ["disposition": "queued"])
        #expect(session.clearQueue().followUp == ["later"])
        let response = t3aAssistant()
        stream.push(.done(reason: .stop, message: response))
        stream.end(response)
        await session.waitForIdle()
    }

    @Test(arguments: ["prompt", "steer", "follow_up"])
    func clientSendsStreamingBehaviorImagesAndReturnsDispositions(command: String) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("t3a-rpc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("rpc.sh")
        try #"""
        #!/bin/sh
        while IFS= read -r line; do
          printf '%s\n' "$line" >> "$T3A_REQUEST_LOG"
          printf '{"id":"req_1","type":"response","command":"%s","success":true,"data":{"disposition":"%s"}}\n' "$T3A_COMMAND" "$T3A_DISPOSITION"
          exit 0
        done
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let requestLog = dir.appendingPathComponent("requests.jsonl")
        let disposition = command == "steer" ? "handled" : "queued"
        let client = RpcClient(options: RpcClientOptions(cliPath: script.path,
            env: ["T3A_REQUEST_LOG": requestLog.path, "T3A_COMMAND": command, "T3A_DISPOSITION": disposition]))
        try await client.start()
        do {
            let images = [ImageContent(data: "base64", mimeType: "image/png")]
            switch command {
            case "prompt": #expect(try await client.prompt("later", images: images, streamingBehavior: .followUp) == .queued)
            case "steer": #expect(try await client.steer("later", images: images) == .handled)
            default: #expect(try await client.followUp("later", images: images) == .queued)
            }
            let data = try Data(contentsOf: requestLog)
            let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(request["type"] as? String == command)
            #expect(request["message"] as? String == "later")
            #expect(request["streamingBehavior"] as? String == (command == "prompt" ? "followUp" : nil))
            #expect((request["images"] as? [[String: String]]) == [["data": "base64", "mimeType": "image/png"]])
        } catch { await client.stop(); throw error }
        await client.stop()
    }
}

extension T3aRpcTests {
    @Test func secondPromptStartsWhileFirstInputIsHeld() async throws {
        let enteredHook = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let queued = DispatchSemaphore(value: 0)
        let inputGate = AsyncStream<Void>.makeStream()
        let providerGate = AsyncStream<Void>.makeStream()
        let session = interceptedSession { event, _ in
            if (event as? InputEvent)?.text == "first" {
                enteredHook.signal()
                for await _ in inputGate.stream {}
            }
            return InputEventResult.continue
        }
        defer { session.dispose() }
        session.modelRegistry.authStorage.setRuntimeApiKey("test", "test-key")
        session.agent.streamFn = { model, _, _ in
            let stream = AssistantMessageEventStream()
            Task {
                for await _ in providerGate.stream {}
                let message = t3aAssistant(model)
                stream.push(.done(reason: .stop, message: message))
                stream.end(message)
            }
            return stream
        }

        let events = LockedState<[[String: AnyCodable]]>([])
        let reads = LockedState(0)
        await runRpcMode(session, output: RpcOutput(write: { event in
            events.withLock { $0.append(event.mapValues(AnyCodable.init)) }
            switch event["id"] as? String {
            case "first": queued.signal()
            case "second": started.signal()
            default: break
            }
        }), readInputLine: {
            let index = reads.withLock { value in
                defer { value += 1 }
                return value
            }
            switch index {
            case 0:
                return #"{"type":"prompt","id":"first","message":"first","streamingBehavior":"followUp"}"#
            case 1:
                #expect(enteredHook.wait(timeout: .now() + 15) == .success)
                #expect(!session.isStreaming)
                return #"{"type":"prompt","id":"second","message":"second"}"#
            default:
                #expect(started.wait(timeout: .now() + 15) == .success)
                inputGate.continuation.finish()
                #expect(queued.wait(timeout: .now() + 15) == .success)
                providerGate.continuation.finish()
                return nil
            }
        })

        let sent = events.withLock { $0 }
        let responses = sent.filter { $0["type"]?.value as? String == "response" }
        #expect(responses.compactMap { $0["id"]?.value as? String } == ["second", "first"])
        #expect(responses.compactMap { $0["command"]?.value as? String } == ["prompt", "prompt"])
        #expect(responses.compactMap { $0["success"]?.value as? Bool } == [true, true])
        #expect(responses.compactMap { ($0["data"]?.value as? [String: String])?["disposition"] } == ["started", "queued"])
        let eventTypes = sent.compactMap { $0["type"]?.value as? String }
        #expect(eventTypes.filter { $0 == "agent_start" }.count == 1)
        #expect(eventTypes.filter { $0 == "agent_settled" }.count == 1)
        let responseIndex = try #require(sent.firstIndex { $0["id"]?.value as? String == "second" })
        let startIndex = try #require(eventTypes.firstIndex(of: "agent_start"))
        #expect(responseIndex < startIndex)
    }

    @Test(arguments: [true, false])
    func dialogDuringPromptPreflight(deliverAnswer: Bool) async throws {
        let signal = CancellationToken()
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            Issue.record("The RPC input dialog did not finish")
            signal.cancel()
        }
        defer { deadline.cancel() }
        let session = interceptedSession { _, context in
            let answer = await context.ui.input("Name", nil, options: ExtensionUIDialogOptions(signal: signal))
            #expect(answer == (deliverAnswer ? "Ada" : nil))
            return InputEventResult.handled
        }
        defer { session.dispose() }

        let requested = DispatchSemaphore(value: 0)
        let dialogID = LockedState<String?>(nil)
        let events = LockedState<[[String: AnyCodable]]>([])
        let reads = LockedState(0)
        await runRpcMode(session, output: RpcOutput(write: { event in
            events.withLock { $0.append(event.mapValues(AnyCodable.init)) }
            if event["type"] as? String == "hook_ui_request", event["method"] as? String == "input" {
                dialogID.withLock { $0 = event["id"] as? String }
                requested.signal()
            }
        }), readInputLine: {
            let index = reads.withLock { value in
                defer { value += 1 }
                return value
            }
            switch index {
            case 0:
                return #"{"type":"prompt","id":"name","message":"ask"}"#
            case 1:
                #expect(requested.wait(timeout: .now() + 15) == .success)
                guard deliverAnswer, let id = dialogID.withLock({ $0 }) else { return nil }
                return #"{"type":"hook_ui_response","id":"\#(id)","value":"Ada"}"#
            default:
                return nil
            }
        })

        let sent = events.withLock { $0 }
        #expect(sent.compactMap { $0["type"]?.value as? String } == ["hook_ui_request", "response"])
        let reply = try #require(sent.last)
        #expect(reply["id"]?.value as? String == "name")
        #expect(reply["success"]?.value as? Bool == true)
        #expect((reply["data"]?.value as? [String: String])?["disposition"] == "handled")
    }
}

extension T3aRpcTests {
    @available(macOS 26.0, *)
    @Test func rejectedDeferredPromptRespondsOnce() async throws {
        let current = LockedState<AgentSession?>(nil)
        let pending = LockedState<Task<Void, Never>?>(nil)
        let replies = LockedState<[[String: AnyCodable]]>([])
        let output = RpcOutput(write: { reply in
            replies.withLock { $0.append(reply.mapValues(AnyCodable.init)) }
        })
        let fail = RegisteredCommand(name: "fail", handler: { _, _ in
            throw AgentSessionError.alreadyProcessingQueue
        })
        let manager = SessionManager.inMemory("/tmp")
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.authStorage.setRuntimeApiKey("test", "test-key")
        let hook = LoadedHook(path: "<deferred>", resolvedPath: "<deferred>", handlers: [
            "agent_settled": [{ _, _ in
                let session = try #require(current.withLock { $0 })
                // Enter dispatch before this hook returns and the session drains its deferred actions.
                let request = Task.immediate {
                    _ = await dispatchRpcCommand("prompt", ["id": "deferred", "message": "/fail"], session, output)
                }
                pending.withLock { $0 = request }
                return nil
            }]
        ], commands: ["fail": fail], isExtension: true)
        let session = t3aSession(manager: manager, registry: registry, runner: HookRunner([hook], "/tmp", manager, registry))
        current.withLock { $0 = session }
        defer { current.withLock { $0 = nil }; session.dispose() }
        session.agent.streamFn = { model, _, _ in
            let stream = AssistantMessageEventStream()
            let message = t3aAssistant(model)
            stream.push(.done(reason: .stop, message: message))
            stream.end(message)
            return stream
        }

        try await session.prompt("start")
        let request = try #require(pending.withLock { $0 })
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            Issue.record("The deferred prompt did not return its response")
            request.cancel()
        }
        defer { deadline.cancel() }
        await request.value
        let sent = replies.withLock { $0 }
        #expect(sent.count == 1)
        let reply = try #require(sent.first)
        #expect(reply["id"]?.value as? String == "deferred")
        #expect(reply["success"]?.value as? Bool == false)
        #expect(reply["error"]?.value as? String == "Prompt preflight returned no disposition")
    }
}

extension T3aRpcTests {
    @Test func eofLeavesAnExternalRunWithItsOwner() async throws {
        let session = t3aSession()
        defer { session.dispose() }
        let stream = AssistantMessageEventStream()
        session.agent.streamFn = { _, _, options in
            _ = options.signal?.onCancel {
                stream.push(.error(reason: .aborted, error: t3aAssistant()))
            }
            return stream
        }
        let run = try await session.submitPrompt("started by the host")
        await runRpcMode(session, output: RpcOutput(write: { _ in }), readInputLine: { nil })
        #expect(session.isStreaming)
        let message = t3aAssistant()
        stream.push(.done(reason: .stop, message: message))
        stream.end(message)
        try await run.value
    }

    @Test func eofAbortsActivePrompt() async throws {
        let streaming = DispatchSemaphore(value: 0)
        let request = LockedState(true)
        let cancelled = LockedState(false)
        let replies = LockedState<[[String: AnyCodable]]>([])
        let session = t3aSession()
        defer { session.dispose() }
        session.agent.streamFn = { model, _, options in
            let stream = AssistantMessageEventStream()
            var aborted = t3aAssistant(model)
            aborted.stopReason = .aborted
            let message = aborted
            _ = options.signal?.onCancel {
                cancelled.withLock { $0 = true }
                stream.push(.error(reason: .aborted, error: message))
                stream.end(message)
            }
            streaming.signal()
            return stream
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            Issue.record("EOF did not abort the streaming RPC session")
            await session.abort()
        }
        defer { deadline.cancel() }
        await runRpcMode(session, output: RpcOutput(write: { event in
            if event["type"] as? String == "response" {
                replies.withLock { $0.append(event.mapValues(AnyCodable.init)) }
            }
        }), readInputLine: {
            if request.withLock({ first in defer { first = false }; return first }) {
                return #"{"type":"prompt","id":"run","message":"start"}"#
            }
            #expect(streaming.wait(timeout: .now() + 15) == .success)
            return nil
        })
        #expect(cancelled.withLock { $0 })
        let sent = replies.withLock { $0 }
        #expect(sent.count == 1)
        #expect(sent.first?["id"]?.value as? String == "run")
        #expect((sent.first?["data"]?.value as? [String: String])?["disposition"] == "started")
    }
}
