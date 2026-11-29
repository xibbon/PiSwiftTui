import Foundation
import MiniTui
import Testing
@testable import PiSwiftCodingAgentCLI

@Suite("CT2 argument intake", .serialized)
struct CT2ArgumentTests {
    @Test func returnsArgumentsUnchangedWithoutAgentDir() {
        #expect(takeAgentDirArgument(["--session", "abc"]) ==
            .success(arguments: ["--session", "abc"], directory: nil))
    }

    @Test func takesFlagInAnyPosition() {
        #expect(takeAgentDirArgument(["--agent-dir", "/tmp/agent", "install", "npm:foo"]) ==
            .success(arguments: ["install", "npm:foo"], directory: "/tmp/agent"))
        #expect(takeAgentDirArgument(["--session", "abc", "--agent-dir", "/tmp/agent"]) ==
            .success(arguments: ["--session", "abc"], directory: "/tmp/agent"))
    }

    @Test func lastAgentDirWins() {
        #expect(takeAgentDirArgument(["--agent-dir", "/a", "--agent-dir", "/b"]) ==
            .success(arguments: [], directory: "/b"))
    }

    @Test func makesAgentDirAbsoluteAndExpandsTilde() {
        #expect(absoluteAgentDirectory("relative/agent", cwd: "/work") == "/work/relative/agent")
        #expect(absoluteAgentDirectory("~/custom-agent", home: "/home/user") == "/home/user/custom-agent")
    }

    @Test func leavesMessagesAfterDoubleDash() {
        #expect(takeAgentDirArgument(["-p", "--", "--agent-dir", "/a"]) ==
            .success(arguments: ["-p", "--", "--agent-dir", "/a"], directory: nil))
    }

    @Test func reportsMissingDirectory() {
        #expect(takeAgentDirArgument(["--agent-dir"]) == .failure("--agent-dir requires a directory"))
        #expect(takeAgentDirArgument(["--agent-dir", ""]) == .failure("--agent-dir requires a directory"))
    }

    @Test func takesResumeTokenWithoutReadingProcessEnvironment() {
        var environment = ["OSC7577_TOKEN": "test", "OTHER": "keep"]
        #expect(takeProgramResumeToken(environment: &environment) == "test")
        #expect(environment == ["OTHER": "keep"])
    }

    @Test func recordsRestrictionAndResourceFlagsAsTypedInOrder() {
        let flags = captureResumeFlags(["-t", "read,grep", "--no-extensions", "-e", "./ext.ts",
            "--extension", "/abs/other.ts", "--skill", "./skills", "--append-system-prompt", "Be terse", "-na"])
        #expect(flags == ["-t", "read,grep", "--no-extensions", "-e", "./ext.ts",
            "--extension", "/abs/other.ts", "--skill", "./skills", "--append-system-prompt", "Be terse", "-na"])
    }

    @Test func resumeKeepsEqualsAliasesAndSwiftResources() {
        #expect(captureResumeFlags(["--tools=read", "-m", "a,b", "--models=a", "--skills", "x",
            "--hook", "h.js", "--tool", "t.js", "--nc"]) ==
            ["--tools=read", "-m", "a,b", "--models=a", "--skills", "x", "--hook", "h.js",
             "--tool", "t.js", "--nc"])
        #expect(captureResumeFlags(["--name=foo", "-t", "read", "--", "--no-tools"]) == ["-t", "read"])
        #expect(captureResumeFlags(["--agent-dir", "./private", "--tools=read"]) == ["--tools=read"])
        for name in ResumeFlags.values {
            #expect(captureResumeFlags(["\(name)=value", "--no-tools"]) == ["\(name)=value", "--no-tools"])
        }
        for name in ResumeFlags.otherValues {
            #expect(captureResumeFlags(["\(name)=value", "-t", "read"]) == ["-t", "read"])
        }
    }

    @Test func everyCLIOptionHasAResumeDecision() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/PiSwiftCodingAgentCLI/CLIOptions.swift")
        let lines = try String(contentsOf: source, encoding: .utf8).components(separatedBy: .newlines)
        let pattern = try NSRegularExpression(pattern: #"\.custom(?:Long|Short)\("([^"]+)"\)"#)
        var names = Set<String>()
        for (index, line) in lines.enumerated() where line.contains("@Option(") || line.contains("@Flag(") {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            let matches = pattern.matches(in: line, range: range)
            if matches.isEmpty {
                let declaration = lines[index + 1]
                let property = try #require(declaration.components(separatedBy: "var ").last?
                    .components(separatedBy: ":").first?.trimmingCharacters(in: .whitespaces))
                let kebab = property.reduce(into: "") { result, character in
                    if character.isUppercase { result.append("-") }
                    result.append(contentsOf: character.lowercased())
                }
                names.insert("--" + kebab)
            } else {
                for match in matches {
                    let value = try #require(Range(match.range(at: 1), in: line))
                    let prefix = line[Range(match.range, in: line)!].hasPrefix(".customShort") ? "-" : "--"
                    names.insert(prefix + line[value])
                }
            }
        }
        let classified = ResumeFlags.values.union(ResumeFlags.switches).union(ResumeFlags.notRestrictions)
        #expect(names.subtracting(classified).isEmpty)
        #expect(["-xt", "-nt", "-nbt", "-ne", "-ns", "-np", "-a", "-na", "-nc"]
            .allSatisfy { classified.contains($0) })
    }

    @Test func acceptsTaggedResourceFlagsAndAliases() throws {
        let processed = PiCodingAgentCLI.preprocessArguments(["--skill", "./skills", "--prompt-template",
            "./prompt.md", "--no-themes", "-a", "-nc"])
        let options = try CLIOptions.parse(processed)
        #expect(options.toArgs().skills == ["./skills"])
        #expect(options.promptTemplates == ["./prompt.md"])
        #expect(options.noThemes)
        #expect(options.approve)
        #expect(options.noContextFiles)
    }

    @Test func leavesOutSessionSecretsCosmeticsAndMessages() {
        let flags = captureResumeFlags(["--model", "sonnet", "--thinking", "high", "--api-key", "secret",
            "--session", "abc", "-c", "--offline", "--tools", "read", "@notes.md", "hello", "--", "--no-tools"])
        #expect(flags == ["--tools", "read"])
        #expect(captureResumeFlags(["--model", "--no-tools"]) == [])
    }

    @Test func makesCLIReadModelsFromAgentDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ct2-agent-dir-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = root.appendingPathComponent("agent")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        let models = #"{"providers":{"local":{"baseUrl":"http://127.0.0.1:9/v1","api":"openai-completions","apiKey":"test","models":[{"id":"agent-dir-model"}]}}}"#
        try models.write(to: agent.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        let executable = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/pi-coding-agent")
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = root
        process.arguments = ["--list-models", "agent-dir", "--agent-dir", "agent"]
        process.environment = ProcessInfo.processInfo.environment.merging(["PI_OFFLINE": "1", "PI_HYPERLINKS": "0"])
            { _, new in new }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() }
            catch { continuation.resume(throwing: error) }
        }
        let text = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let errors = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(process.terminationStatus == 0)
        #expect(text.contains("agent-dir-model"))
        #expect(errors.isEmpty)
    }
}
