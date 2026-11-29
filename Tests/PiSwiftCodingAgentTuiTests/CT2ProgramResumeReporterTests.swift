import MiniTui
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor
private final class CT2ResumeFixture {
    var command: ProgramResumeCommand?
    var writes: [String] = []
    lazy var reporter = ProgramResumeReporter(token: "test", getCommand: { [unowned self] in command },
                                              send: { [unowned self] in writes.append($0) })
    init(_ command: ProgramResumeCommand? = nil) { self.command = command }
    static func session(_ id: String) -> ProgramResumeCommand {
        ProgramResumeCommand(argv: ["pi", "--session", id], cwd: "/work")
    }
}

@MainActor @Suite("CT2 program resume reporter")
struct CT2ProgramResumeReporterTests {
    @Test func reportsResumeCommandWithAuthenticatedPidAndTime() {
        let fixture = CT2ResumeFixture(CT2ResumeFixture.session("a"))
        fixture.reporter.report()
        #expect(fixture.writes.count == 1)
        #expect(fixture.writes[0].contains("\u{001B}]7577;pid="))
        #expect(fixture.writes[0].contains(":time="))
        #expect(fixture.writes[0].contains(":argv="))
        #expect(fixture.writes[0].contains(":mac="))
    }

    @Test func reportsOnlyWhenCommandChanges() {
        let fixture = CT2ResumeFixture(CT2ResumeFixture.session("a"))
        fixture.reporter.report()
        fixture.reporter.report()
        fixture.command = CT2ResumeFixture.session("b")
        fixture.reporter.report()
        #expect(fixture.writes.count == 2)
    }

    @Test func sendsNothingUntilSessionExistsAndClearsWhenItGoesAway() {
        let fixture = CT2ResumeFixture()
        fixture.reporter.report()
        #expect(fixture.writes.isEmpty)
        fixture.command = CT2ResumeFixture.session("a")
        fixture.reporter.report()
        fixture.command = nil
        fixture.reporter.report()
        #expect(fixture.writes.count == 2)
        #expect(fixture.writes[1].contains(":clear=1:"))
    }

    @Test func reportIfNoneChecksOnlyWithoutReportedCommand() {
        let fixture = CT2ResumeFixture()
        fixture.reporter.reportIfNone()
        fixture.command = CT2ResumeFixture.session("a")
        fixture.reporter.reportIfNone()
        fixture.reporter.reportIfNone()
        #expect(fixture.writes.count == 1)
        fixture.command = nil
        fixture.reporter.report()
        #expect(fixture.writes.count == 2)
    }

    @Test func reportsUnchangedCommandAgainAfterSuspend() {
        let fixture = CT2ResumeFixture(CT2ResumeFixture.session("a"))
        fixture.reporter.report()
        fixture.reporter.reportAgain()
        #expect(fixture.writes.count == 2)
    }

    @Test func doesNotReportAgainWhenThereWasNothing() {
        let fixture = CT2ResumeFixture()
        fixture.reporter.reportAgain()
        #expect(fixture.writes.isEmpty)
    }

    @Test func clearsCommandOnQuitOnce() {
        let fixture = CT2ResumeFixture(CT2ResumeFixture.session("a"))
        fixture.reporter.clear()
        fixture.reporter.report()
        fixture.reporter.clear()
        fixture.reporter.clear()
        #expect(fixture.writes.count == 2)
        #expect(fixture.writes[1].contains(":clear=1:"))
    }

    @Test func clearsUnreportableCommand() {
        let fixture = CT2ResumeFixture(CT2ResumeFixture.session("a"))
        fixture.reporter.report()
        fixture.command = ProgramResumeCommand(argv: ["pi", "--session", "a"], cwd: "/bad\npath")
        fixture.reporter.report()
        #expect(fixture.writes.count == 2)
        #expect(fixture.writes[1].contains(":clear=1:"))
    }
}
