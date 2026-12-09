import Foundation
import PiSwiftAI
import PiSwiftAgent
@testable import PiSwiftCodingAgent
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
    @Test(arguments: ["abort", "prompt", "get_state"])
    func commandsAfterPromptObserveItsRun(_ command: String) async throws {
        let session = interceptedSession { event, _ in
            if (event as? InputEvent)?.text == "first" {
                // Give a command that bypasses preflight time to reach the session.
                try await Task.sleep(for: .milliseconds(80))
            }
            return InputEventResult.continue
        }
        defer { session.dispose() }
        session.modelRegistry.authStorage.setRuntimeApiKey("test", "test-key")
        session.agent.streamFn = { model, _, options in
            let stream = AssistantMessageEventStream()
            var reply = t3aAssistant(model)
            reply.stopReason = .aborted
            let aborted = reply
            _ = options.signal?.onCancel {
                stream.push(.error(reason: .aborted, error: aborted))
                stream.end(aborted)
            }
            return stream
        }

        let settledAfterAbort = LockedState(false)
        let events = LockedState<[[String: AnyCodable]]>([])
        let next = DispatchSemaphore(value: 0)
        let lines = LockedState([
            #"{"type":"prompt","id":"first","message":"first"}"#,
            #"{"type":"\#(command)","id":"second","message":"later","streamingBehavior":"followUp"}"#,
        ])
        await runRpcMode(session, output: RpcOutput(write: { event in
            events.withLock { $0.append(event.mapValues(AnyCodable.init)) }
            if event["type"] as? String == "agent_settled", event["aborted"] as? Bool == true {
                settledAfterAbort.withLock { $0 = true }
            }
            guard event["type"] as? String == "response" else { return }
            if event["id"] as? String == "second" {
                if command == "abort" { #expect(settledAfterAbort.withLock { $0 }) }
                next.signal()
            }
        }), readInputLine: {
            if let line = lines.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return line }
            #expect(next.wait(timeout: .now() + 3) == .success)
            return nil
        })

        let output = events.withLock { $0 }
        let types = output.compactMap { $0["type"]?.value as? String }
        #expect(types.filter { $0 == "agent_start" }.count == 1)
        #expect(types.filter { $0 == "agent_settled" }.count == 1)
        let responseIndex = try #require(output.firstIndex { $0["id"]?.value as? String == "first" })
        let startIndex = try #require(types.firstIndex(of: "agent_start"))
        #expect(responseIndex < startIndex)
        let sent = output.filter { $0["type"]?.value as? String == "response" }
        #expect(sent.compactMap { $0["id"]?.value as? String } == ["first", "second"])
        #expect(sent.compactMap { $0["success"]?.value as? Bool } == [true, true])
        let first = try #require(sent.first?["data"]?.value as? [String: Any])
        #expect(first["disposition"] as? String == "started")
        let second = sent.last?["data"]?.value as? [String: Any]
        if command == "prompt" { #expect(second?["disposition"] as? String == "queued") }
        if command == "get_state" { #expect(second?["isStreaming"] as? Bool == true) }
    }

    @Test(arguments: ["steer", "new_session"])
    func dialogReplyBypassesAnActiveCommand(_ command: String) async throws {
        let manager = SessionManager.inMemory("/tmp")
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let handler: HookHandler = { _, context in
            let answer = await context.ui.input("Name", nil, options: ExtensionUIDialogOptions(timeout: 1500))
            #expect(answer == "Ada")
            if command == "steer" { return InputEventResult.handled }
            return SessionBeforeSwitchResult(cancel: true)
        }
        let hook = LoadedHook(path: "<dialog>", resolvedPath: "<dialog>",
            handlers: [command == "steer" ? "input" : "session_before_switch": [handler]], isExtension: true)
        let session = t3aSession(manager: manager, registry: registry, runner: HookRunner([hook], "/tmp", manager, registry))
        defer { session.dispose() }
        let dialogRequested = DispatchSemaphore(value: 0)
        let requestID = LockedState<String?>(nil)
        let replies = LockedState<[String]>([])
        let reads = LockedState(0)
        await runRpcMode(session, output: RpcOutput(write: { item in
            if item["method"] as? String == "input" {
                requestID.withLock { $0 = item["id"] as? String }
                dialogRequested.signal()
            } else if item["type"] as? String == "response", let id = item["id"] as? String {
                replies.withLock { $0.append(id) }
            }
        }), readInputLine: {
            let index = reads.withLock { index in defer { index += 1 }; return index }
            switch index {
            case 0: return #"{"type":"\#(command)","message":"question","id":"ask"}"#
            case 1: return #"{"type":"get_state","id":"state"}"#
            case 2:
                guard dialogRequested.wait(timeout: .now() + 2) == .success, let id = requestID.withLock({ $0 }) else { return nil }
                return #"{"type":"hook_ui_response","id":"\#(id)","value":"Ada"}"#
            default: return nil
            }
        })
        #expect(replies.withLock { $0 } == ["ask", "state"])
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
    private static func settlementSession(command: RegisteredCommand) -> AgentSession {
        let manager = SessionManager.inMemory("/tmp")
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        registry.authStorage.setRuntimeApiKey("test", "test-key")
        let hook = LoadedHook(path: "<deferred>", resolvedPath: "<deferred>", handlers: [
            "agent_settled": [{ _, context in
                let answer = await context.ui.input("Finish settlement", nil, options: ExtensionUIDialogOptions(timeout: 3000))
                #expect(answer == "yes")
                return nil
            }]
        ], commands: [command.name: command], isExtension: true)
        let session = t3aSession(manager: manager, registry: registry, runner: HookRunner([hook], "/tmp", manager, registry))
        session.agent.streamFn = { model, _, _ in
            let stream = AssistantMessageEventStream()
            let message = t3aAssistant(model)
            stream.push(.done(reason: .stop, message: message))
            stream.end(message)
            return stream
        }

        return session
    }

    @Test func rejectedDeferredPromptRespondsOnce() async throws {
        let fail = RegisteredCommand(name: "fail", handler: { _, _ in
            throw AgentSessionError.alreadyProcessingQueue
        })
        let session = Self.settlementSession(command: fail)
        defer { session.dispose() }
        let dialog = DispatchSemaphore(value: 0), state = DispatchSemaphore(value: 0)
        let dialogID = LockedState("")
        let replies = LockedState<[[String: AnyCodable]]>([])
        let reads = LockedState(0)
        await runRpcMode(session, output: RpcOutput(write: { event in
            if event["type"] as? String == "hook_ui_request", let id = event["id"] as? String {
                dialogID.withLock { $0 = id }
                dialog.signal()
            }
            if event["type"] as? String == "response" {
                replies.withLock { $0.append(event.mapValues(AnyCodable.init)) }
                if event["id"] as? String == "state" { state.signal() }
            }
        }), readInputLine: {
            let index = reads.withLock { n in defer { n += 1 }; return n }
            switch index {
            case 0: return #"{"type":"prompt","id":"first","message":"start"}"#
            case 1:
                guard dialog.wait(timeout: .now() + 2) == .success else { return nil }
                return #"{"type":"prompt","id":"deferred","message":"/fail"}"#
            case 2: return #"{"type":"get_state","id":"state"}"#
            case 3:
                guard state.wait(timeout: .now() + 2) == .success else { return nil }
                return #"{"type":"hook_ui_response","id":"\#(dialogID.withLock { $0 })","value":"yes"}"#
            default: return nil
            }
        })
        let sent = replies.withLock { $0 }
        #expect(sent.compactMap { $0["id"]?.value as? String } == ["first", "state", "deferred"])
        let reply = try #require(sent.last)
        #expect(reply["command"]?.value as? String == "prompt")
        #expect(reply["success"]?.value as? Bool == false)
        #expect(reply["error"]?.value as? String == AgentSessionError.alreadyProcessingQueue.localizedDescription)
    }

    @Test func eofAfterDeferredPromptLosesBothCallbacks() async {
        // A stuck pending command cannot be cancelled by the test task.
        await #expect(processExitsWith: .success) {
            try await Self.checkEOFWithReleasedCallbacks()
        }
    }

    private static func checkEOFWithReleasedCallbacks() async throws {
        let executed = LockedState<[String]>([])
        let drained = DispatchSemaphore(value: 0)
        let session = settlementSession(command: RegisteredCommand(name: "probe", handler: { argument, _ in
            executed.withLock { $0.append(argument) }
            if argument == "dropped" { drained.signal() }
        }))
        defer { session.dispose() }
        let callbacks = LockedState<PromptOptions?>(nil)
        let dialog = DispatchSemaphore(value: 0)
        let dialogID = LockedState("")
        let replies = LockedState<[[String: AnyCodable]]>([])
        let reads = LockedState(0)
        let eof = LockedState<ContinuousClock.Instant?>(nil)
        await runRpcMode(session, output: RpcOutput(write: { event in
            if event["type"] as? String == "hook_ui_request", let id = event["id"] as? String {
                dialogID.withLock { $0 = id }
                dialog.signal()
            }
            if event["type"] as? String == "response" {
                replies.withLock { $0.append(event.mapValues(AnyCodable.init)) }
            }
        }), submitPrompt: { message, options in
            guard message == "/probe dropped", var forwarded = options else {
                return try await session.submitPrompt(message, options: options)
            }
            // Both prompts use the real settlement queue. For one prompt the test owns
            // the RPC callbacks and can release them before the session drains the queue.
            callbacks.withLock { $0 = options }
            forwarded.preflightResult = { value in callbacks.withLock { $0 }?.preflightResult?(value) }
            forwarded.deferredPreflightError = { error in callbacks.withLock { $0 }?.deferredPreflightError?(error) }
            return try await session.submitPrompt(message, options: forwarded)
        }, readInputLine: {
            let index = reads.withLock { n in defer { n += 1 }; return n }
            switch index {
            case 0: return #"{"type":"prompt","id":"first","message":"start"}"#
            case 1:
                guard dialog.wait(timeout: .now() + 5) == .success else { _exit(11) }
                return #"{"type":"prompt","id":"retained","message":"/probe retained"}"#
            case 2: return #"{"type":"prompt","id":"dropped","message":"/probe dropped"}"#
            case 3: return #"{"type":"abort","id":"abort"}"#
            case 4:
                let deadline = ContinuousClock.now + .seconds(2)
                while !session.isRunAbortRequested && ContinuousClock.now < deadline {
                    Thread.sleep(forTimeInterval: 0.001)
                }
                guard session.isRunAbortRequested, executed.withLock({ $0.isEmpty }),
                      callbacks.withLock({ $0 != nil }) else { _exit(12) }
                callbacks.withLock { $0 = nil }
                return #"{"type":"hook_ui_response","id":"\#(dialogID.withLock { $0 })","value":"yes"}"#
            default:
                guard drained.wait(timeout: .now() + 5) == .success else { _exit(13) }
                eof.withLock { $0 = .now }
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { _exit(124) }
                return nil
            }
        })
        let ended = try #require(eof.withLock { $0 })
        try #require(ended.duration(to: .now) < .seconds(2))
        try #require(executed.withLock { $0 } == ["retained", "dropped"])
        let sent = replies.withLock { $0 }
        try #require(sent.count == 3)
        try #require(Set(sent.compactMap { $0["id"]?.value as? String }) == ["first", "retained", "abort"])
        try #require(sent.allSatisfy { $0["success"]?.value as? Bool == true })
        let kept = try #require(sent.first { $0["id"]?.value as? String == "retained" })
        try #require((kept["data"]?.value as? [String: String])?["disposition"] == "handled")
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
