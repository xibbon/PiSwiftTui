import Darwin
import Foundation
import MiniTui
import PiSwiftCodingAgent

func resumeArguments(_ manager: SessionManager, agentDir: String = getAgentDir(),
                     defaultAgentDir: Bool = usesDefaultAgentDir(),
                     defaultSessionDir: Bool? = nil) -> [String]? {
    guard manager.isPersisted(), let file = manager.getSessionFile(),
          FileManager.default.fileExists(atPath: file) else { return nil }
    var parts = [APP_NAME]
    if !defaultAgentDir {
        parts += ["--agent-dir", URL(fileURLWithPath: agentDir).standardizedFileURL.path]
    }
    let cwd = manager.getCwd()
    let safePath = "--" + cwd.replacingOccurrences(of: "\\", with: "-")
        .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") + "--"
    let suppliedDefaultDir = URL(fileURLWithPath: agentDir).appendingPathComponent("sessions")
        .appendingPathComponent(safePath).standardizedFileURL.path
    let usesSuppliedDefaultDir = URL(fileURLWithPath: manager.getSessionDir()).standardizedFileURL.path == suppliedDefaultDir
    if !(defaultSessionDir ?? (manager.usesDefaultSessionDir() || usesSuppliedDefaultDir)) {
        parts += ["--session-dir", manager.getSessionDir()]
    }
    parts += ["--session", manager.getSessionId()]
    return parts
}

func programResumeCommand(_ manager: SessionManager, flags: [String],
                          startupCwd: String = FileManager.default.currentDirectoryPath) -> ProgramResumeCommand? {
    guard let argv = resumeArguments(manager) else { return nil }
    let cwd = manager.getCwd()
    if !flags.isEmpty,
       URL(fileURLWithPath: cwd).standardizedFileURL.path != URL(fileURLWithPath: startupCwd).standardizedFileURL.path {
        return nil
    }
    return ProgramResumeCommand(argv: argv + flags, cwd: cwd)
}

func formatResumeCommand(_ manager: SessionManager, stdoutIsTTY: Bool = isatty(STDOUT_FILENO) == 1,
                         agentDir: String = getAgentDir(), defaultAgentDir: Bool = usesDefaultAgentDir(),
                         defaultSessionDir: Bool? = nil) -> String? {
    guard stdoutIsTTY, let parts = resumeArguments(manager, agentDir: agentDir,
        defaultAgentDir: defaultAgentDir, defaultSessionDir: defaultSessionDir) else { return nil }
    return parts.map(quoteIfNeeded).joined(separator: " ")
}

func resumeHintText(_ manager: SessionManager, stdoutIsTTY: Bool = isatty(STDOUT_FILENO) == 1,
                    useColor: Bool = ProcessInfo.processInfo.environment["NO_COLOR"] == nil,
                    agentDir: String = getAgentDir()) -> String? {
    guard let command = formatResumeCommand(manager, stdoutIsTTY: stdoutIsTTY, agentDir: agentDir) else { return nil }
    let label = useColor ? "\u{001B}[2mTo resume this session:\u{001B}[22m" : "To resume this session:"
    return "\(label)\n\(command)\n"
}
