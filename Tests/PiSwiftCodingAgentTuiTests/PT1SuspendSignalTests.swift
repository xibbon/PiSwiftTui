import Darwin
import Foundation
import MiniTui
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private final class PT1SignalTerminal: Terminal {
    var columns = 80
    var rows = 24
    var kittyProtocolActive = false
    var stops = 0
    func start(onInput: @escaping (String) -> Void, onResize: @escaping () -> Void) {}
    func stop() { stops += 1 }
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

@MainActor @Suite("PT1 external suspend", .serialized)
struct PT1SuspendSignalTests {
    @Test("external SIGTSTP uses Ctrl+Z while started and stops listening after stop")
    func externalSignalUsesCtrlZOnlyWhileStarted() async throws {
        let manager = SessionManager.inMemory("/tmp")
        let session = t3aSession(manager: manager)
        defer { session.dispose() }
        let terminal = PT1SignalTerminal()
        let tui = TUI(terminal: terminal)
        let editor = CustomEditor(ui: tui, theme: getEditorTheme(), keybindings: .inMemory())
        let mode = InteractiveMode(session: session, tui: tui, editor: editor)
        let (events, continuation) = AsyncStream<Void>.makeStream()
        mode.suspendProcessForTesting = { continuation.yield(()) }
        mode.installSuspendSignalHandler(on: tui)
        tui.start()
        kill(getpid(), SIGTSTP)
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        #expect(terminal.stops == 1)
        // MiniTui restores the default disposition when it stops. Ignore the
        // second delivered signal only for this serialized test, then restore it.
        let prior = signal(SIGTSTP, SIG_IGN)
        defer { _ = signal(SIGTSTP, prior) }
        kill(getpid(), SIGTSTP)
        #expect(terminal.stops == 1)
    }
}
