import Darwin
import Foundation
import PiSwiftAI
import PiSwiftAgent
import MiniTui
import PiSwiftCodingAgent

struct PrintModeOutput: Sendable {
    let writeString: @Sendable (String) -> Void
    let writeError: @Sendable (String) -> Void
    let flush: @Sendable () -> Void
    var colorDiagnostics = false

    func writeJSONLine(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        writeString(String(decoding: data, as: UTF8.self) + "\n")
    }

    static func standard() -> PrintModeOutput {
        let output = takeOverStdoutForMachineReadableOutput()
        return PrintModeOutput(
            writeString: { output.writeString($0) },
            writeError: { fputs($0, stderr) },
            flush: { fflush(stdout) },
            colorDiagnostics: shouldUseStderrColor()
        )
    }
}

@discardableResult
public func runPrintMode(
    _ session: AgentSession,
    _ mode: Mode,
    _ messages: [String],
    _ initialMessage: String? = nil,
    _ initialImages: [ImageContent]? = nil,
    runtime: AgentSessionRuntime? = nil
) async throws -> Int {
    try await runPrintMode(session, mode, messages, initialMessage, initialImages, runtime: runtime, output: nil)
}

@discardableResult
func runPrintMode(
    _ session: AgentSession,
    _ mode: Mode,
    _ messages: [String],
    _ initialMessage: String? = nil,
    _ initialImages: [ImageContent]? = nil,
    runtime: AgentSessionRuntime? = nil,
    output: PrintModeOutput?
) async throws -> Int {
    let outputJson = mode == .json
    let machineOutput = output ?? .standard()
    let diagnosticRuntime = runtime ?? AgentSessionRuntime(agentDir: getAgentDir(), factory: { _ in
        throw AgentSessionRuntimeError.switchCancelled
    }, initialSession: session)
    let reportDiagnostics: @Sendable () -> Void = { [weak diagnosticRuntime] in
        guard let diagnosticRuntime else { return }
        writeDiagnosticsToStderr(diagnosticRuntime.takeUnreportedDiagnostics(),
            useColor: machineOutput.colorDiagnostics, write: machineOutput.writeError)
    }
    let unsubscribeSession = LockedState<(@Sendable () -> Void)?>(nil)
    let bind: @Sendable (AgentSession) async -> Void = { [weak runtime] session in
        let previous = unsubscribeSession.withLock { $0.take() }
        previous?()
        let unsubscribe = session.subscribe { event in
            guard outputJson else { return }
            // Ordered encoding keeps system-prompt section order in the JSON event stream.
            machineOutput.writeString(encodeSessionEventJSON(event) + "\n")
        }
        unsubscribeSession.withLock { $0 = unsubscribe }
        await installDefaultToolHtmlRenderer(session)
        bindPrintExtensions(session, runtime: runtime, mode: mode, output: machineOutput,
            reportDiagnostics: reportDiagnostics)
    }
    runtime?.setRebindSession { next in
        await NoninteractiveSessionActions.prepareReplacement(next)
        await bind(next)
        // v1.7.0 print-mode.ts:75-77 reports replacement diagnostics on stderr.
        reportDiagnostics()
    }
    defer {
        withExtendedLifetime(diagnosticRuntime) {}
        runtime?.setRebindSession(nil)
        let unsubscribe = unsubscribeSession.withLock { $0.take() }
        unsubscribe?()
    }

    let initialSession = runtime?.session ?? session
    if outputJson, let header = initialSession.sessionManager.getHeader() {
        machineOutput.writeJSONLine(encodeSessionHeader(header))
    }

    await bind(initialSession)
    await initialSession.startExtensions()
    await initialSession.emitCustomToolSessionEvent(.start, previousSessionFile: nil)
    reportDiagnostics()

    if let initialMessage {
        try await (runtime?.session ?? session).prompt(
            initialMessage, options: PromptOptions(expandSlashCommands: nil, images: initialImages))
    }

    for message in messages {
        try await (runtime?.session ?? session).prompt(message)
    }

    let currentSession = runtime?.session ?? session
    await currentSession.waitForIdle()

    if mode == .text {
        let lastMessage = currentSession.agent.state.messages.last
        if case .assistant(let assistant) = lastMessage {
            if assistant.stopReason == .error || assistant.stopReason == .aborted {
                let message = assistant.errorMessage ?? "Request \(assistant.stopReason.rawValue)"
                machineOutput.writeError("\(message)\n")
                machineOutput.flush()
                return 1
            }
            let textBlocks = assistant.content.compactMap { block -> String? in
                if case .text(let text) = block { return text.text }
                return nil
            }
            let combined = textBlocks.joined(separator: "\n")
            if !combined.isEmpty {
                if shouldUseAnsiOutput() {
                    let terminal = ProcessTerminal()
                    let width = max(40, terminal.columns)
                    let rendered = await MainActor.run { () -> String in
                        let markdown = Markdown(combined, paddingX: 0, paddingY: 0, theme: getMarkdownTheme())
                        return markdown.render(width: width).joined(separator: "\n")
                    }
                    machineOutput.writeString(rendered + "\n")
                } else {
                    machineOutput.writeString(combined + "\n")
                }
            }
            if let notice = latestCacheMissNotice(currentSession) {
                machineOutput.writeString(notice + "\n")
            }
            if assistant.stopReason == .length {
                machineOutput.flush()
                machineOutput.writeError("Response was truncated: the model reached its output token limit.\n")
                return 1
            }
        }
    }

    machineOutput.flush()
    return 0
}

private func bindPrintExtensions(_ session: AgentSession, runtime: AgentSessionRuntime?, mode: Mode,
                                 output: PrintModeOutput, reportDiagnostics: @escaping @Sendable () -> Void) {
    if let hookRunner = session.hookRunner {
        let actions = NoninteractiveSessionActions(session: session, runtime: runtime, reportDiagnostics: reportDiagnostics,
            reportError: { output.writeError($0 + "\n") })
        _ = hookRunner.onError { error in
            output.writeError("Extension error (\(error.hookPath)): \(error.error)\n")
        }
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
            newSessionHandler: actions.newSession,
            forkHandler: actions.fork,
            navigateTreeHandler: actions.navigateTree,
            switchSessionOptionsHandler: actions.switchSession,
            reloadHandler: actions.reload,
            isIdle: { [weak session] in
                session?.isIdle ?? false
            },
            waitForIdle: { [weak session] in
                await session?.waitForIdle()
            },
            abort: { [weak session] in
                guard let session else { return }
                Task { [session] in
                    await session.abort()
                }
            },
            hasPendingMessages: { [weak session] in
                (session?.pendingMessageCount ?? 0) > 0
            },
            mode: mode == .json ? .json : .print,
            hasUI: false
        )
    }
}

private func latestCacheMissNotice(_ session: AgentSession) -> String? {
    guard session.settingsManager.getNotices().cacheMisses == true else { return nil }
    let entries = session.sessionManager.getEntries()
    let misses = collectCacheMisses(entries, modelRegistry: session.modelRegistry)
    guard let entry = entries.last(where: {
        if case .message(let message) = $0, case .assistant = message.message { return true }
        return false
    }), let miss = misses[entry.id] else {
        return nil
    }
    let tokens = NumberFormatter.localizedString(from: NSNumber(value: miss.missedTokens), number: .decimal)
    let reason = miss.modelChanged ? " after a model change" : miss.idleMs > CACHE_TTL_MS ? " after cache expiry" : ""
    return "[Prompt cache miss] " + tokens + " tokens re-billed" + reason
}

private func shouldUseAnsiOutput() -> Bool {
    isatty(STDOUT_FILENO) != 0
}

private func encodeSessionHeader(_ header: SessionHeader) -> [String: Any] {
    var dict: [String: Any] = [
        "type": header.type,
        "id": header.id,
        "timestamp": header.timestamp,
        "cwd": header.cwd,
    ]
    if let version = header.version {
        dict["version"] = version
    }
    if let parent = header.parentSession {
        dict["parentSession"] = parent
    }
    return dict
}
