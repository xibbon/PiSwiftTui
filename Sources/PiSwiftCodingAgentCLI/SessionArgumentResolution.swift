import Foundation
import PiSwiftCodingAgent

enum ResolvedSessionArgument: Equatable {
    case path(String)
    case local(String)
    case global(path: String, cwd: String)
    case notFound(String)
}

enum SessionArgumentError: Error, Equatable {
    case notFound(String)
    case requiresResolution(String)
}

func isSessionPathArgument(_ argument: String) -> Bool {
    argument.contains("/") || argument.contains("\\") || argument.hasSuffix(".jsonl")
}

func resolveSessionPathArgument(_ argument: String, cwd: String) -> String {
    let expanded = (argument as NSString).expandingTildeInPath
    let path = expanded.hasPrefix("/") ? expanded : URL(fileURLWithPath: cwd).appendingPathComponent(expanded).path
    return URL(fileURLWithPath: path).standardizedFileURL.path
}

func openSessionArgument(
    _ argument: String, cwd: String, sessionDir: String?, agentDir: String = getAgentDir(),
    announce: (String) -> Void, confirm: (String) async -> Bool
) async throws -> SessionManager? {
    let resolved = await resolveSessionArgument(argument, cwd: cwd, sessionDir: sessionDir, agentDir: agentDir)
    switch resolved {
    case .path(let path), .local(let path):
        return try SessionManager.openValidated(path, sessionDir)
    case .global(let path, let sourceCwd):
        announce("Session found in different project: \(sourceCwd)")
        guard await confirm("Fork this session into current directory?") else {
            announce("Aborted.")
            return nil
        }
        return try SessionManager.forkFrom(path, cwd, sessionDir)
    case .notFound(let value):
        throw SessionArgumentError.notFound(value)
    }
}

func resolveSessionArgument(
    _ argument: String, cwd: String, sessionDir: String?, agentDir: String = getAgentDir()
) async -> ResolvedSessionArgument {
    if isSessionPathArgument(argument) { return .path(resolveSessionPathArgument(argument, cwd: cwd)) }

    let explicit = sessionDir.flatMap { $0.isEmpty ? nil : sessionDirectoryURL($0).path }
    let localDir = explicit ?? getDefaultSessionDir(cwd: cwd, agentDir: agentDir)
    if let exact = SessionManager.findById(cwd, argument, localDir, agentDir: agentDir) { return .local(exact) }
    let local = await SessionManager.list(cwd, localDir, agentDir: agentDir)
    if let prefix = local.first(where: { $0.id.hasPrefix(argument) }) { return .local(prefix.path) }

    let all: [SessionInfo]
    if isProfileSessionDir(localDir, cwd: cwd, agentDir: agentDir) {
        all = await SessionManager.listAll(inAgentDir: agentDir)
    } else {
        all = await SessionManager.listAll(customSessionDir: localDir)
    }
    if let match = all.first(where: { $0.id == argument }) ?? all.first(where: { $0.id.hasPrefix(argument) }) {
        return .global(path: match.path, cwd: match.cwd)
    }
    return .notFound(argument)
}

private func sessionDirectoryURL(_ path: String) -> URL {
    if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL {
        return url.standardizedFileURL
    }
    return URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
}
