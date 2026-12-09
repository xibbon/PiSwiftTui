import Darwin
import Foundation
import MiniTui
import PiSwiftCodingAgent

func resumeArguments(_ manager: SessionManager, agentDir: String = getAgentDir(),
                     defaultAgentDir: Bool = usesDefaultAgentDir()) -> [String]? {
    guard let target = manager.getResumeTarget() else { return nil }
    var parts = [APP_NAME]
    if !defaultAgentDir {
        parts += ["--agent-dir", URL(fileURLWithPath: agentDir).standardizedFileURL.path]
    }
    if let customDirectory = manager.getCustomSessionDir() {
        parts += ["--session-dir", customDirectory]
    }
    parts += ["--session", target]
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
                         agentDir: String = getAgentDir(), defaultAgentDir: Bool = usesDefaultAgentDir()) -> String? {
    guard stdoutIsTTY, let parts = resumeArguments(manager, agentDir: agentDir,
        defaultAgentDir: defaultAgentDir) else { return nil }
    return parts.map(quoteIfNeeded).joined(separator: " ")
}

func resumeHintText(_ manager: SessionManager, stdoutIsTTY: Bool = isatty(STDOUT_FILENO) == 1,
                    useColor: Bool = ProcessInfo.processInfo.environment["NO_COLOR"] == nil,
                    agentDir: String = getAgentDir()) -> String? {
    guard let command = formatResumeCommand(manager, stdoutIsTTY: stdoutIsTTY, agentDir: agentDir) else { return nil }
    let label = useColor ? "\u{001B}[2mTo resume this session:\u{001B}[22m" : "To resume this session:"
    return "\(label)\n\(command)\n"
}
