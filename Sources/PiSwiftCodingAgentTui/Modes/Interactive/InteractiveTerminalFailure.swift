import Foundation
import MiniTui
import PiSwiftCodingAgent
import Synchronization

/// Keep the operation and saved errno in the crash record and diagnostic.
struct InteractiveTerminalFailure: LocalizedError {
    let error: TerminalIOError

    var errorDescription: String? {
        if let code = error.errno {
            return "Terminal \(error.operation) failed on descriptor \(error.descriptor) (errno \(code))."
        }
        return "Terminal input ended on descriptor \(error.descriptor)."
    }
}

/// The I/O queue can start the deadline while the main actor runs a shutdown hook.
final class TerminalLossDeadline: Sendable {
    typealias Schedule = @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
    private enum State { case ready, armed, finishedNormally, finishedAfterLoss }
    private let state = Mutex(State.ready)

    var lost: Bool { state.withLock { $0 == .armed || $0 == .finishedAfterLoss } }

    func arm(schedule: Schedule, forceExit: @escaping @Sendable (Int32) -> Void) -> Bool {
        let first = state.withLock { state in
            guard state == .ready else { return false }
            state = .armed
            return true
        }
        if first {
            schedule(.seconds(5)) { [self] in
                guard finish() else { return }
                killTrackedDetachedChildren()
                forceExit(129)
            }
        }
        return first
    }

    /// The timer and the session owner must not both terminate the process.
    @discardableResult func finish() -> Bool {
        state.withLock { state in
            switch state {
            case .ready: state = .finishedNormally
            case .armed: state = .finishedAfterLoss
            case .finishedNormally, .finishedAfterLoss: return false
            }
            return true
        }
    }
}

/// ProcessTerminal stops I/O at the descriptor. Give injected terminals the same
/// behavior when a frame, timer, or restore callback already holds the terminal.
final class InteractiveHostTerminal: Terminal {
    private let terminal: Terminal
    private let deadline: TerminalLossDeadline
    private var live: Terminal? { deadline.lost ? nil : terminal }

    init(_ terminal: Terminal, deadline: TerminalLossDeadline) {
        self.terminal = terminal
        self.deadline = deadline
    }

    var columns: Int { terminal.columns }
    var rows: Int { terminal.rows }
    var kittyProtocolActive: Bool { live?.kittyProtocolActive ?? false }
    var supportsTerminalQueries: Bool { live?.supportsTerminalQueries ?? false }
    var restoreOnExit: TerminalExitRestoreHandler {
        let restore = terminal.restoreOnExit
        return { [deadline] before, after in
            if !deadline.lost { restore(before, after) }
        }
    }

    func setIOErrorHandler(_ handler: (@Sendable (TerminalIOError) -> Void)?) {
        terminal.setIOErrorHandler(handler)
    }
    func start(onInput: @escaping (String) -> Void, onResize: @escaping () -> Void) {
        live?.start(onInput: onInput, onResize: onResize)
    }
    func stop() { live?.stop() }
    func drainInput(maxMs: Int, idleMs: Int) { live?.drainInput(maxMs: maxMs, idleMs: idleMs) }
    func write(_ data: String) { live?.write(data) }
    func moveBy(lines: Int) { live?.moveBy(lines: lines) }
    func hideCursor() { live?.hideCursor() }
    func showCursor() { live?.showCursor() }
    func clearLine() { live?.clearLine() }
    func clearFromCursor() { live?.clearFromCursor() }
    func clearScreen() { live?.clearScreen() }
    func setTitle(_ title: String) { live?.setTitle(title) }
    func setProgress(_ active: Bool) { live?.setProgress(active) }
}
