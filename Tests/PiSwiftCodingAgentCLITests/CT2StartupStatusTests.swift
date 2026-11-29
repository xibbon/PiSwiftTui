import MiniTui
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

private final class CT2StatusTerminal: Terminal {
    var columns = 80
    var rows = 24
    var kittyProtocolActive = false
    var supportsTerminalQueries = true
    var writes = ""
    func start(onInput: @escaping (String) -> Void, onResize: @escaping () -> Void) {}
    func stop() {}
    func drainInput(maxMs: Int, idleMs: Int) {}
    func write(_ data: String) { writes += data }
    func moveBy(lines: Int) {}
    func hideCursor() {}
    func showCursor() {}
    func clearLine() {}
    func clearFromCursor() {}
    func clearScreen() {}
    func setTitle(_ title: String) {}
}

@MainActor @Suite("CT2 startup program status", .serialized)
struct CT2StartupStatusTests {
    @Test func selectorReportsFirstTitleLineUntilAnswered() {
        let status = startupBlockedStatus("Trust project folder?\n/work/project\n\nDetails")
        #expect(status == ProgramStatus(state: .blocked, app: "pi", kind: .question,
                                        message: "Trust project folder?"))
        let terminal = CT2StatusTerminal()
        let ui = TUI(terminal: terminal)
        ui.programStatusEnvironment = { "1" }
        ui.setProgramStatus(status)
        ui.start()
        #expect(terminal.writes.contains(formatProgramStatus(status)))
        ui.stop()
        #expect(terminal.writes.contains(formatProgramStatus(ProgramStatus(state: .clear))))
    }

    @Test func projectTrustConfirmIsPermission() {
        #expect(startupBlockedStatus("Load project extensions?", kind: .permission).kind == .permission)
    }

    @Test func projectTrustPromptIsPermission() {
        #expect(startupBlockedStatus("Trust project folder?", kind: .permission).message == "Trust project folder?")
    }

    @Test func extensionKindReachesProjectTrustSelect() {
        #expect(startupBlockedStatus("Run project hooks?", kind: .permission).kind == .permission)
    }

    @Test func firstTimeSetupIsPermission() {
        #expect(startupBlockedStatus("Opt-in to anonymous usage data sharing?", kind: .permission)
            == ProgramStatus(state: .blocked, app: "pi", kind: .permission,
                             message: "Opt-in to anonymous usage data sharing?"))
    }

    @Test func inputIsQuestion() {
        #expect(startupBlockedStatus("Project name").kind == .question)
    }
}
