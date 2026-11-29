import MiniTui

@MainActor
final class ProgramResumeReporter {
    private let getCommand: () -> ProgramResumeCommand?
    private let send: (String) -> Void
    private let token: String
    private var reported: ProgramResumeCommand?

    init(token: String, getCommand: @escaping () -> ProgramResumeCommand?, send: @escaping (String) -> Void) {
        self.token = token
        self.getCommand = getCommand
        self.send = send
    }

    func report() {
        let command = getCommand()
        if command != reported { write(command) }
    }

    func reportIfNone() {
        if reported == nil { report() }
    }

    func reportAgain() {
        let command = getCommand()
        if command != nil || reported != nil { write(command) }
    }

    func clear() {
        if reported != nil { write(nil) }
    }

    private func write(_ command: ProgramResumeCommand?) {
        let sender = ProgramResumeSender(token: token)
        let sequence = command.flatMap { formatProgramResume($0, sender: sender) }
            ?? formatProgramResumeClear(sender)
        reported = command
        send(sequence)
    }
}
