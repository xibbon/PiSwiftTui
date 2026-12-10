import Foundation
import Darwin
import Synchronization
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent

final class PendingHookRequests: Sendable {
    private typealias Handler = @Sendable ([String: AnyCodable]) -> Void
    private let state = LockedState<[String: Handler]?>([:])

    func register(_ id: String, handler: @escaping @Sendable ([String: AnyCodable]) -> Void) -> Bool {
        state.withLock { handlers in
            guard handlers != nil else { return false }
            handlers?[id] = handler
            return true
        }
    }

    func resolve(_ id: String, response: [String: AnyCodable]) {
        let handler = state.withLock { handlers in
            handlers?.removeValue(forKey: id)
        }
        handler?(response)
    }

    func contains(_ id: String) -> Bool {
        state.withLock { $0?[id] != nil }
    }

    func close() {
        let handlers = state.withLock { current in
            defer { current = nil }
            return current ?? [:]
        }
        for handler in handlers.values { handler(["cancelled": AnyCodable(true)]) }
    }
}

final class RpcOutput: Sendable {
    private let writeLine: @Sendable (String) -> Void
    let writeError: @Sendable (String) -> Void
    private let useColor: Bool

    init(writeLine: @escaping @Sendable (String) -> Void,
         writeError: @escaping @Sendable (String) -> Void, useColor: Bool) {
        self.writeLine = writeLine
        self.writeError = writeError
        self.useColor = useColor
    }

    convenience init(write: @escaping @Sendable ([String: Any]) -> Void) {
        self.init(writeLine: { line in
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                write(object)
            }
        }, writeError: { fputs($0, stderr) }, useColor: shouldUseStderrColor())
    }

    static func takeOverStdout() -> RpcOutput {
        let output = takeOverStdoutForMachineReadableOutput()
        return RpcOutput(writeLine: { output.writeString($0) },
                         writeError: { fputs($0, stderr) }, useColor: shouldUseStderrColor())
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        sendLine(String(decoding: data, as: UTF8.self))
    }

    /// Send an already-serialized JSON line (keeps ordered system-prompt sections intact).
    func sendLine(_ line: String) {
        writeLine(line + "\n")
    }

    func reportDiagnostics(_ runtime: AgentSessionRuntime?) {
        guard let runtime else { return }
        writeDiagnosticsToStderr(runtime.takeUnreportedDiagnostics(), useColor: useColor, write: writeError)
    }
}

@MainActor
final class RpcHookUIContext: HookUIContext {
    private let output: RpcOutput
    private let pending: PendingHookRequests

    init(output: RpcOutput, pending: PendingHookRequests) {
        self.output = output
        self.pending = pending
    }

    func select(_ title: String, _ options: [String]) async -> String? {
        await select(title, options, options: nil)
    }

    func select(_ title: String, _ options: [String], options dialogOptions: ExtensionUIDialogOptions?) async -> String? {
        await request(options: dialogOptions, defaultValue: nil as String?, payload: [
            "method": "select", "title": title, "options": options,
        ]) { response in
            guard response["cancelled"]?.value as? Bool != true else { return nil }
            return response["value"]?.value as? String
        }
    }

    func confirm(_ title: String, _ message: String) async -> Bool {
        await confirm(title, message, options: nil)
    }

    func confirm(_ title: String, _ message: String, options: ExtensionUIDialogOptions?) async -> Bool {
        await request(options: options, defaultValue: false, payload: [
            "method": "confirm", "title": title, "message": message,
        ]) { response in
            guard response["cancelled"]?.value as? Bool != true else { return false }
            return response["confirmed"]?.value as? Bool ?? false
        }
    }

    func input(_ title: String, _ placeholder: String?) async -> String? {
        await input(title, placeholder, options: nil)
    }

    func input(_ title: String, _ placeholder: String?, options: ExtensionUIDialogOptions?) async -> String? {
        var payload: [String: Any] = ["method": "input", "title": title]
        if let placeholder { payload["placeholder"] = placeholder }
        return await request(options: options, defaultValue: nil as String?, payload: payload) { response in
            guard response["cancelled"]?.value as? Bool != true else { return nil }
            return response["value"]?.value as? String
        }
    }

    private func request<Value: Sendable>(
        options: ExtensionUIDialogOptions?, defaultValue: Value, payload: [String: Any],
        decode: @escaping @Sendable ([String: AnyCodable]) -> Value
    ) async -> Value {
        let id = UUID().uuidString
        var request = payload
        request["type"] = "hook_ui_request"
        request["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return defaultValue }
        let line = String(decoding: data, as: UTF8.self)
        let pending = self.pending
        let output = self.output
        return await runExtensionDialog(options: options, defaultValue: defaultValue) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let registered = pending.register(id) { response in continuation.resume(returning: decode(response)) }
                    guard registered else {
                        continuation.resume(returning: defaultValue)
                        return
                    }
                    if Task.isCancelled {
                        pending.resolve(id, response: ["cancelled": AnyCodable(true)])
                    } else {
                        output.sendLine(line)
                    }
                }
            } onCancel: {
                pending.resolve(id, response: ["cancelled": AnyCodable(true)])
            }
        }
    }

    func notify(_ message: String, _ type: HookNotificationType?) {
        var payload: [String: Any] = [
            "type": "hook_ui_request",
            "id": UUID().uuidString,
            "method": "notify",
            "message": message,
        ]
        if let type { payload["notifyType"] = type.rawValue }
        output.send(payload)
    }

    func setStatus(_ key: String, _ text: String?) {
        output.send([
            "type": "hook_ui_request",
            "id": UUID().uuidString,
            "method": "setStatus",
            "statusKey": key,
            "statusText": text as Any,
        ])
    }

    func setWorkingMessage(_ message: String?) {
        _ = message
    }

    func setWidget(_ key: String, _ content: HookWidgetContent?) {
        switch content {
        case .lines(let lines):
            output.send([
                "type": "hook_ui_request",
                "id": UUID().uuidString,
                "method": "setWidget",
                "widgetKey": key,
                "widgetLines": lines,
            ])
        case .none:
            output.send([
                "type": "hook_ui_request",
                "id": UUID().uuidString,
                "method": "setWidget",
                "widgetKey": key,
                "widgetLines": NSNull(),
            ])
        case .component:
            break
        }
    }

    func setFooter(_ factory: HookFooterFactory?) {
        _ = factory
    }

    func setTitle(_ title: String) {
        output.send([
            "type": "hook_ui_request",
            "id": UUID().uuidString,
            "method": "setTitle",
            "title": title,
        ])
    }

    func custom(_ factory: @escaping HookCustomFactory, options: HookCustomOptions?) async -> HookCustomResult? {
        _ = factory
        _ = options
        return nil
    }

    func pasteToEditor(_ text: String) {
        setEditorText(text)
    }

    func setEditorText(_ text: String) {
        output.send([
            "type": "hook_ui_request",
            "id": UUID().uuidString,
            "method": "set_editor_text",
            "text": text,
        ])
    }

    func getEditorText() -> String {
        ""
    }

    func editor(_ title: String, _ prefill: String?) async -> String? {
        var payload: [String: Any] = ["method": "editor", "title": title]
        if let prefill { payload["prefill"] = prefill }
        return await request(options: nil, defaultValue: nil as String?, payload: payload) { response in
            guard response["cancelled"]?.value as? Bool != true else { return nil }
            return response["value"]?.value as? String
        }
    }

    func setEditorComponent(_ factory: HookEditorComponentFactory?) {
        _ = factory
    }

    func getAllThemes() -> [HookThemeInfo] {
        []
    }

    func getTheme(_ name: String) -> Theme? {
        _ = name
        return nil
    }

    func setTheme(_ theme: HookThemeInput) -> HookThemeResult {
        _ = theme
        return HookThemeResult(success: false, error: "UI not available")
    }

    func getToolsExpanded() -> Bool {
        false
    }

    func setToolsExpanded(_ expanded: Bool) {
        _ = expanded
    }

    var theme: Theme {
        PiSwiftCodingAgent.theme
    }
}

private func makeSuccessResponse(_ id: Any?, _ command: String, _ data: Any? = nil) -> [String: Any] {
    var response: [String: Any] = [
        "type": "response",
        "command": command,
        "success": true,
    ]
    if let id { response["id"] = id }
    if let data { response["data"] = data }
    return response
}

private func makeErrorResponse(_ id: Any?, _ command: String, _ message: String) -> [String: Any] {
    var response: [String: Any] = [
        "type": "response",
        "command": command,
        "success": false,
        "error": message,
    ]
    if let id { response["id"] = id }
    return response
}

/// Each command removes its task when it finishes. EOF joins the remaining tasks.
final class PendingCompactionTasks: Sendable {
    private let tasks = Mutex<[UUID: Task<Void, Never>]>([:])

    var count: Int { tasks.withLock { $0.count } }

    func run(_ operation: @escaping @Sendable () async -> Void) {
        let id = UUID()
        tasks.withLock { entries in
            entries[id] = Task { [self] in
                await operation()
                self.tasks.withLock { $0[id] = nil }
            }
        }
    }

    func waitForAll() async {
        let running = tasks.withLock { Array($0.values) }
        for task in running { await task.value }
    }
}

/// Carries an extension shutdown request across a runtime replacement and the RPC input loop.
public final class RpcShutdownBridge: Sendable {
    private struct State: Sendable {
        var requested = false
        var inputReady = false
        var activeCommands = 0
        var input: AsyncStream<[String: AnyCodable]?>.Continuation?
        var session: AgentSession?
    }
    private let state = LockedState(State())
    let pendingHookRequests = PendingHookRequests()
    private let scheduleCheck: @Sendable (@escaping @Sendable () -> Void) -> Void

    public init() {
        self.scheduleCheck = { check in
            Task {
                await Task.yield()
                check()
            }
        }
    }

    init(scheduleCheck: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        self.scheduleCheck = scheduleCheck
    }

    public func request() {
        let ready = state.withLock { current in
            current.requested = true
            return current.inputReady
        }
        // Match rpc-mode.ts:349-353. Let the requesting handler finish and a line
        // already queued on this turn enter the stream before the idle check runs.
        if ready { scheduleCheck { [self] in completeIfIdle() } }
    }

    func attach(_ input: AsyncStream<[String: AnyCodable]?>.Continuation, session: AgentSession) {
        state.withLock { current in
            current.input = input
            current.session = session
        }
    }

    func inputDidAttach() {
        state.withLock { $0.inputReady = true }
        completeIfIdle()
    }

    @discardableResult
    func enqueue(_ line: String) -> Bool {
        let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        let request = object.map(mapToAnyCodable)
        if request?["type"]?.value as? String == "hook_ui_response" {
            if let request, let id = request["id"]?.value as? String {
                pendingHookRequests.resolve(id, response: request)
            }
            return true
        }
        return state.withLock { current in
            guard let input = current.input else { return false }
            if case .terminated = input.yield(request) { return false }
            return true
        }
    }

    func finishInput() {
        pendingHookRequests.close()
        state.withLock { $0.input?.finish() }
    }

    func beginCommand() { state.withLock { $0.activeCommands += 1 } }

    func endCommand() {
        state.withLock { $0.activeCommands -= 1 }
        completeIfIdle()
    }

    func updateSession(_ session: AgentSession) {
        state.withLock { $0.session = session }
        completeIfIdle()
    }

    func settled(_ session: AgentSession) {
        guard state.withLock({ $0.session === session }) else { return }
        completeIfIdle()
    }

    private func completeIfIdle() {
        state.withLock { current in
            if current.requested && current.inputReady && current.activeCommands == 0 &&
               current.session?.isIdle == true {
                current.input?.finish()
            }
        }
    }
}

public func runRpcMode(_ session: AgentSession, runtime: AgentSessionRuntime? = nil,
                       shutdownBridge: RpcShutdownBridge? = nil) async {
    await runRpcMode(session, runtime: runtime, shutdownBridge: shutdownBridge,
        output: RpcOutput.takeOverStdout(), readInputLine: { readLine() })
}

typealias RpcSubmitPrompt = @Sendable (String, PromptOptions?) async throws -> Task<Void, Error>

// The host can supply input, output, and prompt submission in tests.
func runRpcMode(_ session: AgentSession, runtime: AgentSessionRuntime? = nil,
                shutdownBridge: RpcShutdownBridge? = nil, output: RpcOutput,
                submitPrompt: RpcSubmitPrompt? = nil,
                readInputLine: @escaping @Sendable () -> String?) async {
    let currentSession = LockedState(session)
    let unsubscribeState = LockedState<(@Sendable () -> Void)?>(nil)
    let shutdown = shutdownBridge ?? RpcShutdownBridge()
    let (commands, inputContinuation) = AsyncStream<[String: AnyCodable]?>.makeStream()
    shutdown.attach(inputContinuation, session: session)
    await installDefaultToolHtmlRenderer(session)
    let pendingCommands = PendingCompactionTasks()
    let pendingRuns = PendingCompactionTasks()

    // Upstream refreshes the catalogs here in the background (interactive mode starts its own
    // refresh after TUI initialization). RPC startup must not wait on the network.
    let catalogRefresh = LockedState<Task<Void, Never>?>(nil)
    let startCatalogRefresh: @Sendable (AgentSession) -> Void = { active in
        let task = Task { @MainActor in
            guard !isOfflineEnvironmentEnabled() else { return }
            _ = await runBoundedCatalogRefresh(
                registry: active.modelRegistry,
                signal: CancellationToken()
            )
        }
        catalogRefresh.withLock { current in
            current?.cancel()
            current = task
        }
    }
    startCatalogRefresh(session)
    defer { catalogRefresh.withLock { $0?.cancel(); $0 = nil } }

    let uiContext = await MainActor.run {
        RpcHookUIContext(output: output, pending: shutdown.pendingHookRequests)
    }

    @Sendable func bind(_ session: AgentSession) {
        let unsubscribe = session.subscribe { event in
            output.sendLine(encodeSessionEventJSON(event))
            if case .agentSettled = event { shutdown.settled(session) }
        }
        unsubscribeState.withLock { $0 = unsubscribe }
        guard let hookRunner = session.hookRunner else { return }
        let actions = NoninteractiveSessionActions(session: session, runtime: runtime,
            reportDiagnostics: { [weak runtime] in output.reportDiagnostics(runtime) },
            reportError: { output.writeError($0 + "\n") })
        hookRunner.initialize(
            getModel: { [weak session] in session?.agent.state.model },
            getSystemPrompt: { [weak session] in session?.agent.state.systemPrompt },
            getSystemPromptOptions: { [weak session] in
                session?.getCurrentSystemPromptOptions() ?? BuildSystemPromptOptions()
            },
            isProjectTrusted: { [weak session] in session?.projectTrusted ?? true },
            sendMessageHandler: { [weak session] message, options in
                Task {
                    await session?.sendHookMessage(message, options: options)
                }
            },
            appendEntryHandler: { [weak session] customType, data in
                _ = session?.appendExtensionEntry(customType, data)
            },
            setSessionNameHandler: { [weak session] name in
                _ = session?.sessionManager.appendSessionInfo(name)
            },
            getSessionNameHandler: { [weak session] in
                session?.sessionManager.getSessionName()
            },
            getActiveToolsHandler: { [weak session] in
                session?.getActiveToolNames() ?? []
            },
            getAllToolsHandler: { [weak session] in
                session?.getAllTools() ?? []
            },
            setActiveToolsHandler: { [weak session] toolNames in
                session?.setActiveToolsByName(toolNames)
            },
            newSessionHandler: runtime == nil ? nil : actions.newSession,
            forkHandler: runtime == nil ? nil : actions.fork,
            navigateTreeHandler: actions.navigateTree,
            switchSessionOptionsHandler: runtime == nil ? nil : actions.switchSession,
            shutdownHandler: {
                shutdown.request()
            },
            reloadHandler: actions.reload,
            isIdle: { [weak session] in session?.isIdle ?? true },
            waitForIdle: { [weak session] in await session?.waitForIdle() },
            abort: { [weak session] in Task { await session?.abort() } },
            hasPendingMessages: { [weak session] in (session?.pendingMessageCount ?? 0) > 0 },
            uiContext: uiContext,
            mode: .rpc,
            hasUI: false
        )
        let stopReportingErrors = hookRunner.onError { error in
            output.send([
                "type": "extension_error",
                "extensionPath": error.hookPath,
                "event": error.event,
                "error": error.error,
            ])
        }
        unsubscribeState.withLock { removeListeners in
            removeListeners = {
                unsubscribe()
                stopReportingErrors()
            }
        }
    }

    runtime?.setRebindSession { next in
        await NoninteractiveSessionActions.prepareReplacement(next)
        let previous = unsubscribeState.withLock { value -> (@Sendable () -> Void)? in
            let old = value
            value = nil
            return old
        }
        previous?()
        await installDefaultToolHtmlRenderer(next)
        startCatalogRefresh(next)
        currentSession.withLock { $0 = next }
        shutdown.updateSession(next)
        bind(next)
    }
    defer {
        runtime?.setRebindSession(nil)
        unsubscribeState.withLock { $0?(); $0 = nil }
    }

    bind(session)
    await session.startExtensions()
    await session.emitCustomToolSessionEvent(.start, previousSessionFile: nil)
    output.reportDiagnostics(runtime)
    shutdown.inputDidAttach()
    let inputTask = Task.detached {
        while !Task.isCancelled, let line = readInputLine() {
            if !shutdown.enqueue(line) { break }
        }
        shutdown.finishInput()
    }
    defer { inputTask.cancel(); shutdown.finishInput() }

    for await request in commands {
        guard let request else {
            output.send(makeErrorResponse(nil, "parse", "Failed to parse command"))
            continue
        }
        let dict = request.mapValues(\.jsonValue)
        guard let type = dict["type"] as? String else {
            output.send(makeErrorResponse(dict["id"], "parse", "Missing command type"))
            continue
        }
        let session = currentSession.withLock { $0 }
        shutdown.beginCommand()
        if type == "compact" {
            // Wait for the previous operation to stop before checking the new compaction.
            if !session.isIdle { await session.abort() }
            let finished = LockedState(false)
            pendingCommands.run {
                await dispatchRpcCommand(type, request.mapValues(\.jsonValue), session, output, runtime: runtime)
                finished.withLock { $0 = true }
                shutdown.endCommand()
            }
            // Manual compaction has no start event. A short compaction can finish between checks.
            while !Task.isCancelled && !session.isCompacting && !finished.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(1))
            }
        } else if let submission = await dispatchRpcCommand(type, dict, session, output, runtime: runtime, submitPrompt: submitPrompt) {
            pendingCommands.run {
                if (try? await submission.disposition()) == .started {
                    pendingRuns.run {
                        // A prompt submitted during settlement can have an empty task.
                        // The started disposition means the session now owns its run.
                        await session.waitForIdle()
                        _ = await submission.run.result
                        shutdown.endCommand()
                    }
                } else {
                    shutdown.endCommand()
                }
            }
        } else {
            shutdown.endCommand()
        }
    }
    shutdown.pendingHookRequests.close()
    await pendingCommands.waitForAll()
    let active = currentSession.withLock { $0 }
    if pendingRuns.count > 0, active.isStreaming { await active.abort() }
    await pendingRuns.waitForAll()
}

@discardableResult
func dispatchRpcCommand(_ type: String, _ command: [String: Any], _ session: AgentSession,
                        _ output: RpcOutput, runtime: AgentSessionRuntime? = nil,
                        submitPrompt: RpcSubmitPrompt? = nil) async -> RpcPromptSubmission? {
    if type == "get_messages" {
        output.sendLine(encodeRpcMessagesResponse(command["id"], messages: session.messages))
        return nil
    }
    do {
        if type == "prompt" {
            return try await submitRpcPrompt(command, submit: submitPrompt ?? session.submitPrompt, output: output)
        }
        output.send(try await handleRpcCommand(type, command, session, output, runtime: runtime))
    } catch AgentSessionRuntimeError.switchCancelled where type != "prompt" {
        output.send(makeSuccessResponse(command["id"], type, ["cancelled": true]))
    } catch let error as RpcClientError where type == "prompt" {
        output.send(makeErrorResponse(command["id"], type, error.message))
    } catch {
        output.send(makeErrorResponse(command["id"], type, error.localizedDescription))
    }
    return nil
}

func encodeRpcMessagesResponse(_ id: Any?, messages: [AgentMessage]) -> String {
    let envelope = OrderedJSON.fromFoundation(makeSuccessResponse(id, "get_messages", [:]))
    return replacingJSONMembers(envelope, with: [
        "data": .object([("messages", .array(messages.map(encodeAgentMessageJSON)))])
    ]).serialized()
}

struct RpcPromptSubmission: Sendable {
    let run: Task<Void, Error>
    let preflight: AsyncThrowingStream<PromptDisposition, any Error>

    func disposition() async throws -> PromptDisposition {
        var iterator = preflight.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        return value
    }
}

/// Finish the stream if the prompt owner releases both callbacks without a result.
private final class RpcPromptPreflight: Sendable {
    let continuation: AsyncThrowingStream<PromptDisposition, any Error>.Continuation

    init(_ continuation: AsyncThrowingStream<PromptDisposition, any Error>.Continuation) {
        self.continuation = continuation
    }

    deinit { continuation.finish() }
}

private func submitRpcPrompt(
    _ dict: [String: Any], submit: RpcSubmitPrompt, output: RpcOutput? = nil
) async throws -> RpcPromptSubmission {
    guard let message = dict["message"] as? String else { throw RpcClientError("Missing message") }
    let id = dict["id"].map(AnyCodable.init)
    let (preflight, continuation) = AsyncThrowingStream<PromptDisposition, any Error>.makeStream()
    let guardian = RpcPromptPreflight(continuation)
    var options = PromptOptions(images: decodeImages(dict["images"]), source: .rpc,
        streamingBehavior: (dict["streamingBehavior"] as? String).flatMap(HookInputStreamingBehavior.init(rawValue:)),
        preflightResult: { [guardian] disposition in
            output?.send(makeSuccessResponse(id?.jsonValue, "prompt", ["disposition": disposition.rawValue]))
            guardian.continuation.yield(disposition)
            guardian.continuation.finish()
        })
    options.deferredPreflightError = { [guardian] error in
        let message = (error as? RpcClientError)?.message ?? error.localizedDescription
        output?.send(makeErrorResponse(id?.jsonValue, "prompt", message))
        guardian.continuation.finish(throwing: error)
    }
    let run = try await submit(message, options)
    return RpcPromptSubmission(run: run, preflight: preflight)
}

func handleRpcCommand(
    _ commandType: String,
    _ dict: [String: Any],
    _ session: AgentSession,
    _ output: RpcOutput,
    runtime: AgentSessionRuntime? = nil
) async throws -> [String: Any] {
    let idValue = dict["id"]

    switch commandType {
    case "prompt":
        guard dict["message"] is String else { return makeErrorResponse(idValue, "prompt", "Missing message") }
        let submission = try await submitRpcPrompt(dict, submit: session.submitPrompt)
        return makeSuccessResponse(idValue, "prompt", ["disposition": try await submission.disposition().rawValue])

    case "steer":
        guard let message = dict["message"] as? String else {
            return makeErrorResponse(idValue, "steer", "Missing message")
        }
        let disposition = await session.steer(message, images: decodeImages(dict["images"]), source: .rpc)
        return makeSuccessResponse(idValue, "steer", ["disposition": disposition.rawValue])

    case "follow_up":
        guard let message = dict["message"] as? String else {
            return makeErrorResponse(idValue, "follow_up", "Missing message")
        }
        let disposition = await session.followUp(message, images: decodeImages(dict["images"]), source: .rpc)
        return makeSuccessResponse(idValue, "follow_up", ["disposition": disposition.rawValue])

    case "clear_queue":
        let cleared = session.clearQueue()
        return makeSuccessResponse(idValue, "clear_queue", ["steering": cleared.steering, "followUp": cleared.followUp])

    case "abort":
        await session.abort()
        return makeSuccessResponse(idValue, "abort", nil)

    case "new_session":
        let parentSession = dict["parentSession"] as? String
        let options = parentSession.map { NewSessionOptions(parentSession: $0) }
        if let runtime {
            try await runtime.newSessionRebinding(options)
            output.reportDiagnostics(runtime)
            return makeSuccessResponse(idValue, "new_session", ["cancelled": false])
        }
        let cancelled = !(await session.newSession(options))
        return makeSuccessResponse(idValue, "new_session", ["cancelled": cancelled])

    case "get_state":
        let state: [String: Any] = [
            "model": modelToDict(session.agent.state.model),
            "thinkingLevel": session.agent.state.thinkingLevel.rawValue,
            "isStreaming": session.isStreaming,
            "isCompacting": session.isCompacting,
            "steeringMode": session.steeringMode,
            "followUpMode": session.followUpMode,
            "sessionFile": session.sessionFile as Any,
            "sessionId": session.sessionId,
            "sessionName": session.sessionManager.getSessionName() as Any,
            "autoCompactionEnabled": session.autoCompactionEnabled,
            "messageCount": session.messages.count,
            "pendingMessageCount": session.pendingMessageCount,
        ]
        return makeSuccessResponse(idValue, "get_state", state)

    case "set_session_name":
        guard let name = dict["name"] as? String else {
            return makeErrorResponse(idValue, "set_session_name", "Missing name")
        }
        session.sessionManager.appendSessionInfo(name)
        return makeSuccessResponse(idValue, "set_session_name", nil)

    case "set_model":
        guard let provider = dict["provider"] as? String,
              let modelId = dict["modelId"] as? String else {
            return makeErrorResponse(idValue, "set_model", "Missing provider/modelId")
        }
        guard let model = session.modelRegistry.find(provider, modelId) else {
            return makeErrorResponse(idValue, "set_model", "Model not found: \(provider)/\(modelId)")
        }
        try await session.setModel(model, options: ModelMutationOptions(persist: false))
        return makeSuccessResponse(idValue, "set_model", modelToDict(model))

    case "cycle_model":
        let result = try await session.cycleModel(direction: .forward, options: ModelMutationOptions(persist: false))
        if let result {
            return makeSuccessResponse(idValue, "cycle_model", [
                "model": modelToDict(result.model),
                "thinkingLevel": result.thinkingLevel.rawValue,
                "isScoped": result.isScoped,
            ])
        }
        return makeSuccessResponse(idValue, "cycle_model", NSNull())

    case "get_available_models":
        let models = await session.getAvailableModels().map { modelToDict($0) }
        return makeSuccessResponse(idValue, "get_available_models", ["models": models])

    case "set_thinking_level":
        guard let raw = dict["level"] as? String,
              let level = ThinkingLevel(rawValue: raw) else {
            return makeErrorResponse(idValue, "set_thinking_level", "Invalid thinking level")
        }
        session.setThinkingLevel(level, options: ModelMutationOptions(persist: false))
        return makeSuccessResponse(idValue, "set_thinking_level", nil)

    case "cycle_thinking_level":
        if let level = session.cycleThinkingLevel(options: ModelMutationOptions(persist: false)) {
            return makeSuccessResponse(idValue, "cycle_thinking_level", ["level": level.rawValue])
        }
        return makeSuccessResponse(idValue, "cycle_thinking_level", NSNull())

    case "set_steering_mode":
        guard let raw = dict["mode"] as? String,
              let mode = AgentSteeringMode(rawValue: raw) else {
            return makeErrorResponse(idValue, "set_steering_mode", "Invalid steering mode")
        }
        session.setSteeringMode(mode)
        return makeSuccessResponse(idValue, "set_steering_mode", nil)

    case "set_follow_up_mode":
        guard let raw = dict["mode"] as? String,
              let mode = AgentFollowUpMode(rawValue: raw) else {
            return makeErrorResponse(idValue, "set_follow_up_mode", "Invalid follow-up mode")
        }
        session.setFollowUpMode(mode)
        return makeSuccessResponse(idValue, "set_follow_up_mode", nil)

    case "compact":
        let customInstructions = dict["customInstructions"] as? String
        let result = try await session.compact(customInstructions: customInstructions)
        return makeSuccessResponse(idValue, "compact", [
            "summary": result.summary,
            "firstKeptEntryId": result.firstKeptEntryId,
            "tokensBefore": result.tokensBefore,
            "details": result.details?.jsonValue as Any,
        ])

    case "set_auto_compaction":
        guard let enabled = dict["enabled"] as? Bool else {
            return makeErrorResponse(idValue, "set_auto_compaction", "Missing enabled")
        }
        session.setAutoCompactionEnabled(enabled)
        return makeSuccessResponse(idValue, "set_auto_compaction", nil)

    case "set_auto_retry":
        guard let enabled = dict["enabled"] as? Bool else {
            return makeErrorResponse(idValue, "set_auto_retry", "Missing enabled")
        }
        session.setAutoRetryEnabled(enabled)
        return makeSuccessResponse(idValue, "set_auto_retry", nil)

    case "abort_retry":
        session.abortRetry()
        return makeSuccessResponse(idValue, "abort_retry", nil)

    case "bash":
        guard let command = dict["command"] as? String else {
            return makeErrorResponse(idValue, "bash", "Missing command")
        }
        let excludeFromContext = dict["excludeFromContext"] as? Bool ?? false
        let result = try await session.executeBash(command, excludeFromContext: excludeFromContext)
        return makeSuccessResponse(idValue, "bash", bashResultToDict(result))

    case "abort_bash":
        session.abortBash()
        return makeSuccessResponse(idValue, "abort_bash", nil)

    case "get_session_stats":
        return makeSuccessResponse(idValue, "get_session_stats", sessionStatsToDict(session.getSessionStats()))

    case "export_html":
        let outputPath = dict["outputPath"] as? String
        let path = try await session.exportToHtml(outputPath)
        return makeSuccessResponse(idValue, "export_html", ["path": path])

    case "switch_session":
        guard let sessionPath = dict["sessionPath"] as? String else {
            return makeErrorResponse(idValue, "switch_session", "Missing sessionPath")
        }
        if let runtime {
            try await runtime.switchSessionRebinding(sessionPath)
            output.reportDiagnostics(runtime)
            return makeSuccessResponse(idValue, "switch_session", ["cancelled": false])
        }
        let cancelled = !(await session.switchSession(sessionPath))
        return makeSuccessResponse(idValue, "switch_session", ["cancelled": cancelled])

    case "fork":
        guard let entryId = dict["entryId"] as? String else {
            return makeErrorResponse(idValue, "fork", "Missing entryId")
        }
        if let runtime {
            let selected = session.getUserMessagesForForking().first { $0.entryId == entryId }
            try await runtime.forkRebinding(entryId)
            output.reportDiagnostics(runtime)
            return makeSuccessResponse(idValue, "fork", ["text": selected?.text ?? "", "cancelled": false])
        }
        let result = try await session.fork(entryId)
        return makeSuccessResponse(idValue, "fork", ["text": result.selectedText, "cancelled": result.cancelled])

    case "clone":
        guard session.sessionManager.getLeafId() != nil else {
            return makeErrorResponse(idValue, "clone", "Cannot clone session: no current entry selected")
        }
        if let runtime {
            try await runtime.cloneAtLeafRebinding()
            output.reportDiagnostics(runtime)
            return makeSuccessResponse(idValue, "clone", ["cancelled": false])
        }
        let cancelled = !(try await session.cloneAtLeaf())
        return makeSuccessResponse(idValue, "clone", ["cancelled": cancelled])

    case "get_fork_messages":
        let messages = session.getUserMessagesForForking().map { ["entryId": $0.entryId, "text": $0.text] }
        return makeSuccessResponse(idValue, "get_fork_messages", ["messages": messages])

    case "get_last_assistant_text":
        return makeSuccessResponse(idValue, "get_last_assistant_text", ["text": session.getLastAssistantText() as Any])

    case "get_commands":
        var commands: [[String: Any]] = []
        if let hookRunner = session.hookRunner {
            for command in hookRunner.getRegisteredCommands() {
                commands.append([
                    "name": command.name,
                    "description": command.description as Any,
                    "source": "extension",
                ])
            }
        }
        for template in session.promptTemplates {
            commands.append([
                "name": template.name,
                "description": template.description,
                "source": "template",
                "location": template.sourceInfo.source,
                "path": template.filePath,
            ])
        }
        for skill in session.resourceLoader.getSkills().skills {
            commands.append([
                "name": "skill:\(skill.name)",
                "description": skill.description,
                "source": "skill",
                "location": skill.sourceInfo.source,
                "path": skill.filePath,
            ])
        }
        return makeSuccessResponse(idValue, "get_commands", ["commands": commands])

    default:
        return makeErrorResponse(idValue, commandType, "Unknown command: \(commandType)")
    }
}

private func decodeImages(_ value: Any?) -> [ImageContent]? {
    guard let list = value as? [[String: Any]] else { return nil }
    let images = list.compactMap { entry -> ImageContent? in
        guard let data = entry["data"] as? String,
              let mimeType = entry["mimeType"] as? String else { return nil }
        return ImageContent(data: data, mimeType: mimeType)
    }
    return images.isEmpty ? nil : images
}

private func mapToAnyCodable(_ dict: [String: Any]) -> [String: AnyCodable] {
    dict.mapValues { AnyCodable($0) }
}

private func modelToDict(_ model: Model) -> [String: Any] {
    var cost = [
        "input": model.cost.input,
        "output": model.cost.output,
        "cacheRead": model.cost.cacheRead,
        "cacheWrite": model.cost.cacheWrite,
    ]
    cost["imageOutput"] = model.cost.imageOutput
    var dict: [String: Any] = [
        "id": model.id,
        "name": model.name,
        "api": model.api.rawValue,
        "provider": model.provider,
        "baseUrl": model.baseUrl,
        "reasoning": model.reasoning,
        "input": model.input.map { $0.rawValue },
        "cost": cost,
        "contextWindow": model.contextWindow,
        "maxTokens": model.maxTokens,
    ]
    dict["rank"] = model.rank
    dict["label"] = model.label
    if let headers = model.headers {
        dict["headers"] = headers
    }
    if let compat = model.compat {
        var compatDict: [String: Any] = [:]
        compatDict["supportsStore"] = compat.supportsStore as Any
        compatDict["supportsDeveloperRole"] = compat.supportsDeveloperRole as Any
        compatDict["supportsReasoningEffort"] = compat.supportsReasoningEffort as Any
        compatDict["maxTokensField"] = compat.maxTokensField?.rawValue as Any
        compatDict["requiresToolResultName"] = compat.requiresToolResultName as Any
        compatDict["requiresAssistantAfterToolResult"] = compat.requiresAssistantAfterToolResult as Any
        compatDict["requiresThinkingAsText"] = compat.requiresThinkingAsText as Any
        compatDict["requiresMistralToolIds"] = compat.requiresMistralToolIds as Any
        compatDict["thinkingFormat"] = compat.thinkingFormat?.rawValue
        compatDict["supportsStrictMode"] = compat.supportsStrictMode
        compatDict["supportsReasoningReplay"] = compat.supportsReasoningReplay
        dict["compat"] = compatDict
    }
    return dict
}

private func bashResultToDict(_ result: BashResult) -> [String: Any] {
    var dict: [String: Any] = [
        "output": result.output,
        "exitCode": result.exitCode as Any,
        "cancelled": result.cancelled,
        "truncated": result.truncated,
        "fullOutputPath": result.fullOutputPath as Any,
    ]
    dict["fullOutputError"] = result.fullOutputError
    return dict
}

private func sessionStatsToDict(_ stats: SessionStats) -> [String: Any] {
    var dict: [String: Any] = [
        "sessionFile": stats.sessionFile as Any,
        "sessionId": stats.sessionId,
        "userMessages": stats.userMessages,
        "assistantMessages": stats.assistantMessages,
        "toolCalls": stats.toolCalls,
        "toolResults": stats.toolResults,
        "totalMessages": stats.totalMessages,
        "tokens": [
            "input": stats.tokens.input,
            "output": stats.tokens.output,
            "cacheRead": stats.tokens.cacheRead,
            "cacheWrite": stats.tokens.cacheWrite,
            "total": stats.tokens.total,
        ],
        "cost": stats.cost,
    ]
    // v0.70.0: surface contextUsage so RPC clients can read token-budget percentages
    // without computing them from raw usage + model.contextWindow. Matches upstream's
    // ContextUsage shape: { tokens: Int|null, contextWindow: Int, percent: Double|null }.
    if let usage = stats.contextUsage {
        dict["contextUsage"] = [
            "tokens": usage.tokens as Any,
            "contextWindow": usage.contextWindow,
            "percent": usage.percent as Any,
        ]
    }
    return dict
}
