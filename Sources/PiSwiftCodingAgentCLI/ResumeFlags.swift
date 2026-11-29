struct StartupResumeContext: Sendable {
    var token: String?
    var flags: [String] = []
    var cwd: String = ""
}

func captureResumeFlags(_ arguments: [String]) -> [String] {
    let flags: Set<String> = ["--tools", "-t", "--exclude-tools", "-xt", "--no-tools", "-nt",
        "--no-builtin-tools", "-nbt", "--extension", "-e", "--no-extensions", "-ne", "--no-mcp",
        "--skill", "--no-skills", "-ns", "--prompt-template", "--no-prompt-templates", "-np",
        "--theme", "--no-themes", "--no-context-files", "-nc", "--system-prompt",
        "--append-system-prompt", "--approve", "-a", "--no-approve", "-na", "--models"]
    let values: Set<String> = ["--tools", "-t", "--exclude-tools", "-xt", "--extension", "-e",
        "--skill", "--prompt-template", "--theme", "--system-prompt", "--append-system-prompt", "--models"]
    let otherValues: Set<String> = ["--provider", "--model", "--api-key", "--mode", "--thinking",
        "--session", "--session-id", "--session-dir", "--fork", "--name", "-n", "--export",
        "--use-theme", "--tui-mode", "--skills", "--hook", "--tool"]
    var captured: [String] = []
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--" { break }
        if flags.contains(argument) {
            captured.append(argument)
            if values.contains(argument), index + 1 < arguments.count {
                index += 1
                captured.append(arguments[index])
            }
        } else if otherValues.contains(argument), index + 1 < arguments.count {
            index += 1
        }
        index += 1
    }
    return captured
}
