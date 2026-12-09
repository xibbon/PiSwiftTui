struct StartupResumeContext: Sendable {
    var token: String?
    var flags: [String] = []
    var cwd: String = ""
}

enum ResumeFlags {
    // Names that select a session or model, control output, or contain a secret.
    static let notRestrictions: Set<String> = [
        "--provider", "--model", "--api-key", "--mode", "--tui-mode", "-c", "--continue",
        "-r", "--resume", "--thinking", "--no-session", "--session", "--name",
        "--use-theme", "--session-id", "--session-dir", "--verbose", "-p", "--print",
        "--export", "--migrate-session-dirs", "--list-models", "-l", "--list-models-search",
        // The tag leaves these out of RESUME_FLAGS (args.ts:78-112) although it has both flags.
        "--offline", "--agent-dir",
    ]
    static let switches: Set<String> = ["--no-tools", "-nt", "--no-builtin-tools", "-nbt",
        "--no-extensions", "-ne", "--no-mcp", "--no-skills", "-ns",
        "--no-prompt-templates", "-np", "--no-themes", "--no-context-files", "--nc", "-nc",
        "--approve", "-a", "--no-approve", "-na"]
    static let values: Set<String> = ["--tools", "-t", "--exclude-tools", "-xt", "--extension", "-e",
        "--skill", "--skills", "--hook", "--tool", "--prompt-template", "--theme", "--system-prompt",
        "--append-system-prompt", "--models", "-m"]
    static let otherValues: Set<String> = ["--provider", "--model", "--api-key", "--mode", "--thinking",
        "--session", "--session-id", "--session-dir", "--fork", "--name", "-n", "--export",
        "--use-theme", "--tui-mode", "--list-models-search", "--agent-dir"]
}

func captureResumeFlags(_ arguments: [String]) -> [String] {
    var captured: [String] = []
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--" { break }
        let name = String(argument.prefix { $0 != "=" })
        let hasInlineValue = name.count != argument.count
        if ResumeFlags.values.contains(name) {
            captured.append(argument)
            if !hasInlineValue, index + 1 < arguments.count {
                index += 1
                captured.append(arguments[index])
            }
        } else if !hasInlineValue, ResumeFlags.switches.contains(argument) {
            captured.append(argument)
        } else if !hasInlineValue, ResumeFlags.otherValues.contains(argument), index + 1 < arguments.count {
            index += 1
        }
        index += 1
    }
    return captured
}
