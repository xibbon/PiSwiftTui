import Darwin
import Foundation
import PiSwiftCodingAgent

func formatResumeCommand(_ manager: SessionManager, stdoutIsTTY: Bool = isatty(STDOUT_FILENO) == 1,
                         agentDir: String = getAgentDir()) -> String? {
    guard stdoutIsTTY, !manager.getSessionDir().isEmpty,
          let file = manager.getSessionFile(), FileManager.default.fileExists(atPath: file) else { return nil }

    var parts = [APP_NAME]
    let cwd = URL(fileURLWithPath: manager.getCwd()).standardizedFileURL.path
    let safePath = "--" + cwd.replacingOccurrences(of: "\\", with: "-")
        .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-") + "--"
    let defaultDir = URL(fileURLWithPath: agentDir).appendingPathComponent("sessions")
        .appendingPathComponent(safePath).standardizedFileURL.path
    if URL(fileURLWithPath: manager.getSessionDir()).standardizedFileURL.path != defaultDir {
        parts += ["--session-dir", quoteIfNeeded(manager.getSessionDir())]
    }
    parts += ["--session", manager.getSessionId()]
    return parts.joined(separator: " ")
}

func resumeHintText(_ manager: SessionManager, stdoutIsTTY: Bool = isatty(STDOUT_FILENO) == 1,
                    useColor: Bool = ProcessInfo.processInfo.environment["NO_COLOR"] == nil,
                    agentDir: String = getAgentDir()) -> String? {
    guard let command = formatResumeCommand(manager, stdoutIsTTY: stdoutIsTTY, agentDir: agentDir) else { return nil }
    let label = useColor ? "\u{001B}[2mTo resume this session:\u{001B}[22m" : "To resume this session:"
    return "\(label)\n\(command)\n"
}
