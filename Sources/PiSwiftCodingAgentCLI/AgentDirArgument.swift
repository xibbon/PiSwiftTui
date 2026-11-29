import Foundation

enum AgentDirArgumentResult: Equatable {
    case success(arguments: [String], directory: String?)
    case failure(String)
}

func takeAgentDirArgument(_ arguments: [String]) -> AgentDirArgumentResult {
    var remaining: [String] = []
    var directory: String?
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--" {
            remaining.append(contentsOf: arguments[index...])
            break
        }
        if argument == "--agent-dir" {
            index += 1
            guard index < arguments.count, !arguments[index].isEmpty else {
                return .failure("--agent-dir requires a directory")
            }
            directory = arguments[index]
        } else {
            remaining.append(argument)
        }
        index += 1
    }
    return .success(arguments: remaining, directory: directory)
}

func absoluteAgentDirectory(_ directory: String, cwd: String = FileManager.default.currentDirectoryPath,
                            home: String = NSHomeDirectory()) -> String {
    let expanded = directory == "~" ? home
        : (directory.hasPrefix("~/") ? home + String(directory.dropFirst()) : directory)
    let path = expanded.hasPrefix("/") ? expanded : cwd + "/" + expanded
    return URL(fileURLWithPath: path).standardizedFileURL.path
}
