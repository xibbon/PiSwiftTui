import Dispatch
import Foundation
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private final class RpcTranscript: Sendable {
    let stdout = LockedState("")
    let stderr = LockedState("")

    func output(onLine: @escaping @Sendable (String) -> Void = { _ in }) -> RpcOutput {
        RpcOutput(writeLine: { line in
            self.stdout.withLock { $0 += line }
            onLine(line)
        }, writeError: { text in self.stderr.withLock { $0 += text } }, useColor: false)
    }

    func messages() throws -> [[String: Any]] {
        let text = stdout.withLock { $0 }
        #expect(text.isEmpty || text.hasSuffix("\n"))
        return try text.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }
}

private struct RpcEventFailure: LocalizedError {
    var errorDescription: String? { "handler failed" }
}

@Suite struct PT2RpcTests {
    private func checkStart(_ command: String? = nil, reason: String? = nil) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-rpc-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = SessionManager.create(directory.path, directory.path)
        let entryId = manager.appendMessage(.user(UserMessage(content: .text("fork here"))))
        let target = SessionManager.create(directory.path, directory.path)
        target.appendMessage(.user(UserMessage(content: .text("resume here"))))

        let trace = LockedState<[String]>([])
        @Sendable func session(_ manager: SessionManager) throws -> AgentSession {
            let loaded = ExtensionLoader.load(InlineExtension(name: "marker") { api in
                api.registerCommand("prepare") { _, context in
                    let result = await context.newSession(HookNewSessionOptions(setup: { manager in
                        manager.appendSessionInfo("prepared")
                        trace.withLock { $0.append("setup") }
                    }))
                    #expect(!result.cancelled)
                }
                api.on("session_before_switch") { (event: SessionBeforeSwitchEvent, _: HookContext) in
                    trace.withLock { $0.append("before-switch:\(event.reason.rawValue)") }
                    return nil
                }
                api.on("session_before_fork") { (event: SessionBeforeForkEvent, _: HookContext) in
                    trace.withLock { $0.append("before-fork:\(event.position.rawValue)") }
                    return nil
                }
                api.on("session_shutdown") { (event: SessionShutdownEvent, _: HookContext) in
                    trace.withLock { $0.append("shutdown:\(event.reason.rawValue)") }
                    return nil
                }
                api.on("session_start") { [weak api] (event: SessionStartEvent, context: HookContext) in
                    if command == "prompt", event.reason == .new {
                        #expect(context.sessionManager.getSessionName() == "prepared")
                    }
                    trace.withLock { $0.append(event.reason.rawValue) }
                    api?.appendEntry("start-marker", ["reason": event.reason.rawValue])
                    return nil
                }
                api.on("resources_discover") { (event: ResourcesDiscoverEvent, _: HookContext) in
                    trace.withLock { $0.append("discover:\(event.reason.rawValue)") }
                    return ResourcesDiscoverResult()
                }
            }, cwd: directory.path, eventBus: EventBusImpl())
            let hook = try #require(loaded.hook)
            let registry = ModelRegistry(AuthStorage.inMemory(), nil,
                modelsStore: InMemoryModelsStore(), networkEnabled: false)
            return t3aSession(manager: manager, registry: registry,
                runner: HookRunner([hook], directory.path, manager, registry))
        }
        let initial = try session(manager)
        let runtime = AgentSessionRuntime(agentDir: directory.path,
            factory: { args in try session(args.sessionManager) }, initialSession: initial)
        defer { runtime.dispose() }

        var input: String?
        if let command {
            var request = ["type": command, "id": "replace"]
            if command == "switch_session" { request["sessionPath"] = target.getSessionFile() }
            if command == "fork" { request["entryId"] = entryId }
            if command == "prompt" { request["message"] = "/prepare" }
            input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        }
        let commands = LockedState(input)
        let transcript = RpcTranscript()
        await runRpcMode(initial, runtime: runtime, output: transcript.output { line in
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
               let entry = object["entry"] as? [String: Any],
               entry["customType"] as? String == "start-marker",
               let data = entry["data"] as? [String: String], let reason = data["reason"] {
                trace.withLock { $0.append("wire:\(reason)") }
            }
        }, readInputLine: {
            commands.withLock { command in
                defer { command = nil }
                return command
            }
        })

        var expected = ["startup", "wire:startup", "discover:startup"]
        if let reason {
            switch command {
            case "fork": expected.append("before-fork:before")
            case "clone": expected.append("before-fork:at")
            default: expected.append("before-switch:\(reason)")
            }
            expected.append("shutdown:\(reason)")
            if command == "prompt" { expected.append("setup") }
            expected += [reason, "wire:\(reason)", "discover:startup"]
        }
        #expect(trace.withLock { $0 } == expected)
        let lines = try transcript.messages()
        let types = lines.compactMap { $0["type"] as? String }
        #expect(types == (command == nil ? ["entry_appended"] : ["entry_appended", "entry_appended", "response"]))
        #expect(transcript.stderr.withLock { $0.isEmpty })
        if let command {
            let response = try #require(lines.last)
            #expect(response["command"] as? String == command)
            #expect(response["success"] as? Bool == true)
            let data = try #require(response["data"] as? [String: Any])
            if command == "prompt" {
                #expect(data["disposition"] as? String == "handled")
            } else {
                #expect(data["cancelled"] as? Bool == false)
            }
            if command == "fork" { #expect(data["text"] as? String == "fork here") }
        }
    }

    @Test("streams entries appended by the startup session_start")
    func startup() async throws { try await checkStart() }

    @Test("new_session")
    func newSession() async throws { try await checkStart("new_session", reason: "new") }

    @Test("an extension command prepares its new session before session_start")
    func preparesExtensionSession() async throws { try await checkStart("prompt", reason: "new") }

    @Test("switch_session")
    func switchSession() async throws { try await checkStart("switch_session", reason: "resume") }

    @Test("fork")
    func fork() async throws { try await checkStart("fork", reason: "fork") }

    @Test("clone")
    func clone() async throws { try await checkStart("clone", reason: "fork") }

    @Test("reports a throwing handler to the extension error listener instead of stderr")
    func extensionError() async throws {
        let manager = SessionManager.inMemory("/tmp")
        let bus = EventBusImpl()
        let loaded = ExtensionLoader.load(InlineExtension(name: "boom") { api in
            api.events.on("test:boom") { _ in throw RpcEventFailure() }
            api.on("session_start") { (_: SessionStartEvent, _: HookContext) in
                bus.emit("test:boom", nil)
                return nil
            }
        }, cwd: "/tmp", eventBus: bus)
        let hook = try #require(loaded.hook)
        let registry = ModelRegistry(AuthStorage.inMemory(), nil,
            modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let session = t3aSession(manager: manager, registry: registry,
            runner: HookRunner([hook], "/tmp", manager, registry))
        defer { session.dispose() }
        let transcript = RpcTranscript()
        let delivered = DispatchSemaphore(value: 0)
        await runRpcMode(session, output: transcript.output { _ in delivered.signal() },
            readInputLine: {
                #expect(delivered.wait(timeout: .now() + 10) == .success)
                return nil
            })
        let lines = try transcript.messages()
        #expect(lines.count == 1)
        let error = try #require(lines.first)
        #expect(error as? [String: String] == ["type": "extension_error", "extensionPath": "<inline:boom>",
                                                "event": "events:test:boom", "error": "handler failed"])
        #expect(transcript.stderr.withLock { $0.isEmpty })
        guard case .extensionError(let decoded) = decodeRpcEvent(error) else {
            Issue.record("Expected a typed extension_error event")
            return
        }
        #expect(decoded.extensionPath == "<inline:boom>")
        #expect(decoded.event == "events:test:boom")
        #expect(decoded.error == "handler failed")
        guard case .unknown(let future) = decodeRpcEvent(["type": "future_event", "value": "preserved"]) else {
            Issue.record("Expected an unknown event")
            return
        }
        #expect(future["value"]?.value as? String == "preserved")
    }

    @Test("get_last_assistant_text returns the prior answer after an abort or a provider error")
    func lastAssistantText() async throws {
        for reason in [StopReason.aborted, .error] {
            let session = t3aSession()
            defer { session.dispose() }
            session.sessionManager.appendMessage(.assistant(t3aAssistant()))
            session.refreshContext()
            let (started, ready) = AsyncStream<Void>.makeStream()
            session.agent.streamFn = { model, _, options in
                let stream = AssistantMessageEventStream()
                var message = t3aAssistant(model)
                message.content = []
                message.stopReason = reason
                message.errorMessage = reason == .aborted ? "Aborted" : "400 invalid_request_error"
                let failure = message
                let finish: @Sendable () -> Void = {
                    stream.push(.error(reason: reason, error: failure))
                    stream.end(failure)
                }
                if reason == .aborted, let signal = options.signal {
                    _ = signal.onCancel(finish)
                } else {
                    finish()
                }
                ready.finish()
                return stream
            }
            let output = RpcOutput(write: { _ in })
            let prompt = try await handleRpcCommand("prompt", ["message": "next turn"], session, output)
            #expect(prompt["success"] as? Bool == true)
            if reason == .aborted {
                for await _ in started {}
                let abort = try await handleRpcCommand("abort", [:], session, output)
                #expect(abort["success"] as? Bool == true)
            }
            await session.waitForIdle()
            guard case .assistant(let last) = session.messages.last else {
                Issue.record("Expected a failed assistant message")
                return
            }
            #expect(last.stopReason == reason)
            let transcript = RpcTranscript()
            let input = LockedState(true)
            await runRpcMode(session, output: transcript.output(), readInputLine: {
                input.withLock { pending in
                    guard pending else { return nil }
                    pending = false
                    return #"{"id":"last","type":"get_last_assistant_text"}"#
                }
            })
            let lines = try transcript.messages()
            #expect(lines.count == 1)
            let response = try #require(lines.first)
            #expect(response["success"] as? Bool == true)
            #expect((response["data"] as? [String: String])?["text"] == "answer")
            #expect(transcript.stderr.withLock { $0.isEmpty })
        }
    }
}
