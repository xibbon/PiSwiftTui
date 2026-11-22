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

    let localDir = sessionDir ?? getDefaultSessionDir(cwd: cwd, agentDir: agentDir)
    if let exact = SessionManager.findById(cwd, argument, localDir) { return .local(exact) }
    let local = await SessionManager.list(cwd, localDir)
    if let prefix = local.first(where: { $0.id.hasPrefix(argument) }) { return .local(prefix.path) }

    let all: [SessionInfo]
    if let sessionDir, !sessionDir.isEmpty {
        all = await listAllSessionsInDirectory(sessionDir)
    } else {
        all = await SessionManager.listAll(inAgentDir: agentDir)
    }
    if let match = all.first(where: { $0.id == argument }) ?? all.first(where: { $0.id.hasPrefix(argument) }) {
        return .global(path: match.path, cwd: match.cwd)
    }
    return .notFound(argument)
}

/// The library's project list filters a custom directory by cwd. Inspect each cwd, then use that list API.
private func listAllSessionsInDirectory(_ directory: String) async -> [SessionInfo] {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return [] }
    let paths = names.filter { $0.hasSuffix(".jsonl") }.map { URL(fileURLWithPath: directory).appendingPathComponent($0).path }
    let cwds = Set(paths.compactMap { try? SessionManager.openValidated($0).getCwd() })
    var sessions: [SessionInfo] = []
    for cwd in cwds { sessions += await SessionManager.list(cwd, directory) }
    return sessions.sorted {
        if $0.modified != $1.modified { return $0.modified > $1.modified }
        return $0.path > $1.path
    }
}
