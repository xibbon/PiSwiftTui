import Darwin
import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftAgent
import PiSwiftCodingAgent
import Synchronization
import Testing
@testable import PiSwiftCodingAgentTui

private final class ShutdownTrace: Sendable {
    private let events = Mutex<[String]>([])
    func add(_ event: String) { events.withLock { $0.append(event) } }
    func clear() { events.withLock { $0.removeAll() } }
    var values: [String] { events.withLock { $0 } }
}

private final class ShutdownTerminal: Terminal {
    let trace: ShutdownTrace
    private let callback = Mutex<(@Sendable (TerminalIOError) -> Void)?>(nil)
    var columns = 80
    var rows = 24
    var kittyProtocolActive = false
    var startError: TerminalIOError?
    var stopError: TerminalIOError?
    var handlerAtStart = false
    var restored = false
    var lost = false
    private(set) var writesAfterLoss: [String] = []
    init(_ trace: ShutdownTrace) { self.trace = trace }
    var hasHandler: Bool { callback.withLock { $0 != nil } }
    func setIOErrorHandler(_ handler: (@Sendable (TerminalIOError) -> Void)?) {
        callback.withLock { $0 = handler }
    }
    func savedHandler() -> (@Sendable (TerminalIOError) -> Void)? { callback.withLock { $0 } }
    func report(_ error: TerminalIOError) {
        if error.isTerminalLoss { lost = true }
        savedHandler()?(error)
    }
    func start(onInput: @escaping (String) -> Void, onResize: @escaping () -> Void) {
        handlerAtStart = hasHandler
        trace.add("start")
        if let startError { report(startError) }
    }
    func stop() {
        trace.add("stop")
        if let stopError { report(stopError) }
        restored = !lost
    }
    func drainInput(maxMs: Int, idleMs: Int) { trace.add("drain") }
    func write(_ data: String) {
        if lost {
            writesAfterLoss.append(data)
        } else {
            trace.add("write:\(data)")
        }
    }
    func moveBy(lines: Int) { write("move") }
    func hideCursor() { write("hide") }
    func showCursor() { write("show") }
    func clearLine() { write("clear line") }
    func clearFromCursor() { write("clear from cursor") }
    func clearScreen() { write("clear screen") }
    func setTitle(_ title: String) { write(title) }
    func setProgress(_ active: Bool) { write("progress:\(active)") }
}

@MainActor
private final class ShutdownHost {
    let directory: URL
    let trace = ShutdownTrace()
    let terminal: ShutdownTerminal
    let session: AgentSession
    let runtime: AgentSessionRuntime?
    let tui: TUI
    let mode: InteractiveMode
    var exits: [Int32] = []

    init(cleanup: (@Sendable () async -> Void)? = nil, startup: Bool = false,
         bashOperations: (any BashOperations)? = nil) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-shutdown-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        terminal = ShutdownTerminal(trace)
        let manager = SessionManager.inMemory(directory.path)
        let registry = ModelRegistry(AuthStorage.inMemory(), nil, modelsStore: InMemoryModelsStore(), networkEnabled: false)
        let trace = trace
        let handler: HookHandler = { _, _ in
            trace.add("cleanup start")
            await cleanup?()
            trace.add("cleanup end")
            return nil
        }
        var handlers: [String: [HookHandler]] = ["session_shutdown": [handler]]
        if let bashOperations {
            handlers["user_bash"] = [{ _, _ in UserBashEventResult(operations: bashOperations) }]
        }
        let runner = HookRunner([LoadedHook(path: "test", resolvedPath: "test", handlers: handlers,
            isExtension: true)], directory.path, manager, registry)
        let model = getModel(provider: .openai, modelId: "gpt-4o-mini")
        session = AgentSession(config: AgentSessionConfig(
            agent: Agent(AgentOptions(initialState: AgentState(systemPrompt: "", model: model, tools: []))),
            sessionManager: manager, settingsManager: .inMemory(),
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: directory.path, settingsManager: .inMemory())),
            hookRunner: runner, modelRegistry: registry
        ))
        tui = TUI(terminal: terminal)
        if startup {
            let initial = session
            runtime = AgentSessionRuntime(agentDir: directory.path, factory: { _ in initial }, initialSession: initial)
            mode = InteractiveMode(session: session, version: "test", runtime: runtime, terminal: terminal)
        } else {
            runtime = nil
            let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
            mode = InteractiveMode(session: session, tui: tui, editor: editor)
        }
        mode.crashLog = CrashLog(path: directory.appendingPathComponent("crashes.json").path)
        mode.exitProcess = { [weak self] status in self?.exits.append(status) }
        mode.forceTerminalLossExit = { status in Issue.record("Unexpected forced exit \(status)") }
        if !startup { mode.registerTerminalIOErrorHandler() }
    }

    func close() {
        session.dispose()
        try? FileManager.default.removeItem(at: directory)
    }
    var crashExists: Bool { FileManager.default.fileExists(atPath: mode.crashLog.path) }
}

private actor ShutdownGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private func runLossTestInChild(directory: URL) async throws {
    let child = Process()
    let runner = URL(fileURLWithPath: CommandLine.arguments[0])
    try #require(runner.lastPathComponent == "swiftpm-testing-helper")
    let binary = try #require(Bundle(for: ShutdownTrace.self).executableURL)
    child.executableURL = runner
    child.arguments = ["--test-bundle-path", binary.path, "--testing-library", "swift-testing",
                       "--filter", "lossAbortsTurnBeforeShutdownAndDisposesOnce"]
    var environment = ProcessInfo.processInfo.environment
    environment["PI_CT2_TERMINAL_CHILD"] = "1"
    environment["PI_OFFLINE"] = "1"
    environment[ENV_AGENT_DIR] = directory.path
    child.environment = environment
    let log = directory.appendingPathComponent("test-output")
    try Data().write(to: log)
    let output = try FileHandle(forWritingTo: log)
    defer { try? output.close() }
    child.standardOutput = output
    child.standardError = output
    try child.run()
    defer {
        if child.isRunning { _ = kill(child.processIdentifier, SIGKILL); child.waitUntilExit() }
    }
    let limit = ContinuousClock.now + .seconds(20)
    while child.isRunning && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
    try #require(!child.isRunning, "The terminal-loss child did not finish")
    let text = try String(contentsOf: log, encoding: .utf8)
    #expect(child.terminationReason == .exit && child.terminationStatus == 0, "\(text)")
    #expect(text.contains("Test run with 1 test") && text.contains("passed after"), "\(text)")
}

private final class LossDeadline: Sendable {
    private let timers = Mutex<[(Duration, @Sendable () -> Void)]>([])
    private let forcedExits = Mutex<[Int32]>([])

    @MainActor func install(on host: ShutdownHost) {
        host.mode.scheduleTerminalLossDeadline = { delay, action in
            self.timers.withLock { $0.append((delay, action)) }
        }
        host.mode.forceTerminalLossExit = { status in self.forcedExits.withLock { $0.append(status) } }
        host.mode.registerTerminalIOErrorHandler()
    }

    var delays: [Duration] { timers.withLock { $0.map { $0.0 } } }
    var exits: [Int32] { forcedExits.withLock { $0 } }

    func advance(to time: Duration) {
        let actions = timers.withLock { $0.filter { $0.0 <= time }.map { $0.1 } }
        for action in actions { action() }
    }
}

@MainActor
@Suite(.serialized) struct TerminalShutdownTests {
    @Test func lossAbortsTurnBeforeShutdownAndDisposesOnce() async throws {
        let host = try ShutdownHost(startup: true)
        defer { host.close() }
        // Full startup installs process-wide signal handlers. Another suite sends SIGTSTP.
        if ProcessInfo.processInfo.environment["PI_CT2_TERMINAL_CHILD"] == nil {
            try await runLossTestInChild(directory: host.directory)
            return
        }
        let deadline = LossDeadline()
        deadline.install(on: host)
        let session = host.session
        let runtime = try #require(host.runtime)
        let trace = host.trace
        let id = session.sessionId
        let unregister = registerSessionResourceCleanup { sessionID in
            if sessionID == id { trace.add("dispose") }
        }
        defer { unregister() }
        session.modelRegistry.authStorage.setRuntimeApiKey("openai", "test-key")
        session.agent.streamFn = { model, _, options in
            let stream = AssistantMessageEventStream()
            var failure = t3aAssistant(model)
            failure.stopReason = .aborted
            let aborted = failure
            _ = options.signal?.onCancel {
                trace.add("turn aborted")
                stream.push(.error(reason: .aborted, error: aborted))
                stream.end(aborted)
            }
            trace.add("stream ready")
            return stream
        }
        let startup = Task { await host.mode.start(initialMessage: "Wait for terminal loss.") }
        for _ in 0..<200 where !trace.values.contains("stream ready") {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(trace.values.contains("stream ready"))
        let error = TerminalIOError.systemCall(operation: .write, descriptor: 1, errno: EPIPE)
        let callback = try #require(host.terminal.savedHandler())
        trace.clear()
        host.terminal.report(error)
        callback(error)
        for _ in 0..<200 where host.exits.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(host.exits == [129])
        await startup.value
        #expect(trace.values == ["turn aborted", "cleanup start", "cleanup end", "dispose"])
        #expect(runtime.session == nil)
        #expect(host.terminal.writesAfterLoss.isEmpty)
        #expect(deadline.delays == [.seconds(5)])
        deadline.advance(to: .seconds(5))
        #expect(deadline.exits.isEmpty)
        #expect(host.mode.crashLog.read().map(\.kind) == [.terminalLost])
        let messages = session.sessionManager.buildSessionContext().messages
        guard case .assistant(let final) = messages.last else {
            Issue.record("Missing assistant message after terminal loss")
            return
        }
        #expect(final.stopReason == .aborted)
    }

    @Test(arguments: [false, true])
    func deadlineEndsBlockedShutdown(_ shutdownAlreadyRunning: Bool) async throws {
        let gate = ShutdownGate()
        let host = try ShutdownHost(cleanup: { await gate.wait() })
        defer { host.close() }
        let deadline = LossDeadline()
        deadline.install(on: host)
        var shutdown: Task<Void, Never>?
        if shutdownAlreadyRunning {
            shutdown = Task { await host.mode.performShutdown(fromSignal: true) }
            for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
            try #require(await gate.entered)
            await host.tui.waitForRender()
        }
        let error = TerminalIOError.endOfFile(descriptor: 0, isTerminalInput: true)
        let callback = try #require(host.terminal.savedHandler())
        host.terminal.report(error)
        callback(error)
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.entered)
        #expect(host.trace.values.filter { $0.hasPrefix("cleanup ") } == ["cleanup start"])
        #expect(host.mode.crashLog.read().map(\.kind) == (shutdownAlreadyRunning ? [] : [.terminalLost]))
        #expect(deadline.delays == [.seconds(5)])
        deadline.advance(to: .milliseconds(4999))
        #expect(host.exits.isEmpty)
        #expect(deadline.exits.isEmpty)
        deadline.advance(to: .seconds(5))
        #expect(deadline.exits == [129])
        await gate.release()
        await shutdown?.value
        for _ in 0..<200 where !host.trace.values.contains("cleanup end") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(host.trace.values.filter { $0.hasPrefix("cleanup ") } == ["cleanup start", "cleanup end"])
        #expect(host.terminal.writesAfterLoss.isEmpty)
        #expect(host.exits.isEmpty)
    }

    @Test func nextHostAnnouncesTerminalLossOnce() throws {
        let host = try ShutdownHost()
        defer { host.close() }
        let failure = InteractiveTerminalFailure(error: .systemCall(operation: .write, descriptor: 1, errno: EPIPE))
        let record = try #require(host.mode.crashLog.append(kind: .terminalLost, error: failure,
            cwd: host.directory.path, version: "test"))
        let date = try #require(ISO8601DateFormatter().date(from: record.timestamp))
        let when = date.formatted(date: .numeric, time: .standard)
        let expected = "pi exited on \(when) because its terminal went away (\(record.message)). Use /resume to continue that session."
        host.mode.announceSavedCrashIfNeeded()
        #expect(toolTestText(host.mode.chatContainer, width: 400).contains(expected))
        let next = try ShutdownHost()
        defer { next.close() }
        next.mode.crashLog = host.mode.crashLog
        next.mode.announceSavedCrashIfNeeded()
        #expect(next.mode.chatContainer.children.isEmpty)
    }

    @Test func signalShutdownCanFinishAfterLoss() async throws {
        let gate = ShutdownGate()
        let host = try ShutdownHost(cleanup: { await gate.wait() })
        defer { host.close() }
        let deadline = LossDeadline()
        deadline.install(on: host)
        let signal = Task { await host.mode.performShutdown(fromSignal: true) }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        await host.tui.waitForRender()
        host.terminal.report(.systemCall(operation: .read, descriptor: 0, errno: EIO))
        #expect(host.exits.isEmpty)
        #expect(deadline.delays == [.seconds(5)])
        await gate.release()
        await signal.value
        #expect(host.trace.values.filter { $0.hasPrefix("cleanup ") } == ["cleanup start", "cleanup end"])
        #expect(!host.crashExists)
        #expect(host.terminal.writesAfterLoss.isEmpty)
        deadline.advance(to: .seconds(5))
        #expect(deadline.exits.isEmpty)
        #expect(host.exits.isEmpty)
    }

    @Test func brokenChildPipeReturnsToTheCommandOwner() async throws {
        struct ClosedPipe: BashOperations {
            func execute(_ command: String, options: BashExecutorOptions?) async throws -> BashResult {
                throw POSIXError(.EPIPE)
            }
        }
        let host = try ShutdownHost(bashOperations: ClosedPipe())
        defer { host.close() }
        let deadline = LossDeadline()
        deadline.install(on: host)
        await host.mode.handleEditorSubmit("!child")
        let message = "Bash command failed: \(POSIXError(.EPIPE).localizedDescription)"
        #expect(toolTestText(host.mode.chatContainer, width: 400).contains(message))
        #expect(deadline.delays.isEmpty)
        #expect(host.exits.isEmpty)
        #expect(!host.crashExists)
        #expect(host.terminal.hasHandler)
    }

    @Test(arguments: [
        TerminalIOError.systemCall(operation: .read, descriptor: 0, errno: EIO),
        .endOfFile(descriptor: 0, isTerminalInput: true),
        .systemCall(operation: .write, descriptor: 1, errno: EPIPE),
        .systemCall(operation: .getAttributes, descriptor: 0, errno: ENOTTY)
    ])
    func lossRunsCleanupAndExitsOnce(_ error: TerminalIOError) async throws {
        let host = try ShutdownHost()
        defer { host.close() }
        let callback = try #require(host.terminal.savedHandler())
        host.terminal.report(error)
        callback(error) // An I/O queue can already have copied the removed callback.
        callback(.systemCall(operation: .read, descriptor: 0, errno: EACCES))
        #expect(host.exits.isEmpty)
        for _ in 0..<200 where host.exits.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(host.exits == [129])
        #expect(host.trace.values == ["cleanup start", "cleanup end"])
        #expect(host.terminal.writesAfterLoss.isEmpty)
        #expect(!host.terminal.restored)
        #expect(!host.terminal.hasHandler)
        let records = host.mode.crashLog.read()
        #expect(records.map(\.kind) == [.terminalLost])
        #expect(records.first?.message == InteractiveTerminalFailure(error: error).localizedDescription)
        #expect(!host.mode.chatContainer.render(width: 80).joined().contains("/bug"))
    }

    @Test func lossFromIOQueueKillsTrackedChild() async throws {
        let host = try ShutdownHost()
        defer { host.close() }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        let pid = child.processIdentifier
        trackDetachedChildPid(pid)
        defer {
            untrackDetachedChildPid(pid)
            if child.isRunning { _ = kill(pid, SIGKILL) }
        }
        let callback = try #require(host.terminal.savedHandler())
        await Task.detached { callback(.systemCall(operation: .read, descriptor: 0, errno: EIO)) }.value
        for _ in 0..<100 where host.exits.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 where child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        #expect(host.exits == [129])
        #expect(!child.isRunning)
        #expect(!getTrackedDetachedChildPids().contains(pid))
        #expect(host.trace.values == ["cleanup start", "cleanup end"])
        #expect(host.mode.crashLog.read().map(\.kind) == [.terminalLost])
    }

    @Test func otherErrorRestoresAndRecordsOnce() throws {
        let host = try ShutdownHost()
        defer { host.close() }
        let callback = try #require(host.terminal.savedHandler())
        callback(.systemCall(operation: .read, descriptor: 0, errno: ECONNREFUSED))
        let firstTrace = host.trace.values
        callback(.systemCall(operation: .read, descriptor: 0, errno: EIO))
        #expect(host.exits == [1])
        #expect(host.trace.values == firstTrace)
        #expect(host.trace.values.contains("stop"))
        #expect(!host.trace.values.contains("cleanup start"))
        #expect(host.terminal.restored)
        #expect(!host.terminal.hasHandler)
        let records = host.mode.crashLog.read()
        #expect(records.count == 1)
        #expect(records.first?.kind == .uncaughtException)
        #expect(records.first?.message.contains("errno \(ECONNREFUSED)") == true)
    }

    @Test(arguments: [false, true])
    func normalShutdownOrderAndHandlerRemoval(_ fromSignal: Bool) async throws {
        let host = try ShutdownHost(cleanup: { await Task.yield() })
        defer { host.close() }
        host.tui.start()
        await host.tui.waitForRender()
        host.trace.clear()
        await host.mode.performShutdown(fromSignal: fromSignal)
        let events = host.trace.values
        let cleanupEnd = try #require(events.firstIndex(of: "cleanup end"))
        let firstWrite = try #require(events.firstIndex { $0.hasPrefix("write:") })
        let stop = try #require(events.firstIndex(of: "stop"))
        let drain = try #require(events.firstIndex(of: "drain"))
        if fromSignal {
            #expect(cleanupEnd < firstWrite)
            #expect(cleanupEnd < drain)
        } else {
            #expect(firstWrite < cleanupEnd)
            #expect(stop < cleanupEnd)
        }
        #expect(drain < stop)
        #expect(host.terminal.restored)
        #expect(!host.terminal.hasHandler)
        #expect(host.exits.isEmpty)
        #expect(!host.crashExists)
    }

    @Test(arguments: [false, true])
    func lossDuringBlockedCleanupExitsAtDeadline(_ fromSignal: Bool) async throws {
        let gate = ShutdownGate()
        let host = try ShutdownHost(cleanup: { await gate.wait() })
        defer { host.close() }
        let deadline = LossDeadline()
        deadline.install(on: host)
        let shutdown = Task { await host.mode.performShutdown(fromSignal: fromSignal) }
        for _ in 0..<100 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        if fromSignal { await host.tui.waitForRender() }
        let beforeLoss = host.trace.values
        host.terminal.report(.systemCall(operation: .read, descriptor: 0, errno: EIO))
        #expect(deadline.delays == [.seconds(5)])
        deadline.advance(to: .milliseconds(4999))
        #expect(deadline.exits.isEmpty)
        #expect(host.exits.isEmpty)
        #expect(host.trace.values == beforeLoss)
        if fromSignal { #expect(!host.trace.values.contains("stop")) }
        #expect(!host.crashExists)
        deadline.advance(to: .seconds(5))
        #expect(deadline.exits == [129])
        await gate.release()
        await shutdown.value
        #expect(host.trace.values.filter { $0 != "cleanup end" } == beforeLoss)
        #expect(host.trace.values.filter { $0.hasPrefix("cleanup ") } == ["cleanup start", "cleanup end"])
        #expect(host.terminal.writesAfterLoss.isEmpty)
        #expect(deadline.exits == [129])
        #expect(host.exits.isEmpty)
    }

    @Test func lossDuringRestoreLetsSignalShutdownFinish() async throws {
        let host = try ShutdownHost()
        defer { host.close() }
        let deadline = LossDeadline()
        deadline.install(on: host)
        host.terminal.stopError = .systemCall(operation: .setAttributes, descriptor: 0, errno: EIO)
        await host.mode.performShutdown(fromSignal: true)
        #expect(deadline.delays == [.seconds(5)])
        deadline.advance(to: .seconds(5))
        #expect(deadline.exits.isEmpty)
        #expect(host.exits.isEmpty)
        #expect(host.trace.values.filter { $0.hasPrefix("cleanup ") } == ["cleanup start", "cleanup end"])
        #expect(host.terminal.writesAfterLoss.isEmpty)
        #expect(!host.crashExists)
        #expect(!host.terminal.restored)
        #expect(!host.terminal.hasHandler)
    }

    @Test func handlerIsInstalledBeforeTerminalStarts() async throws {
        let host = try ShutdownHost(startup: true)
        defer { host.close() }
        host.terminal.startError = .systemCall(operation: .getAttributes, descriptor: 0, errno: ENOTTY)
        await host.mode.start()
        #expect(host.terminal.handlerAtStart)
        #expect(host.exits == [129])
        #expect(!host.terminal.hasHandler)
        #expect(!host.trace.values.contains("stop"))
        #expect(host.trace.values.filter { $0.hasPrefix("cleanup ") } == ["cleanup start", "cleanup end"])
        #expect(host.terminal.writesAfterLoss.isEmpty)
        #expect(host.mode.crashLog.read().map(\.kind) == [.terminalLost])
        #expect(fcntl(STDERR_FILENO, F_GETNOSIGPIPE) == 1)
    }
}
