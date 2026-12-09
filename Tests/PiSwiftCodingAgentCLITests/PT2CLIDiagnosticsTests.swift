import Darwin
import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing

@Suite
struct PT2CLIDiagnosticsTests {
    private static let fallback = "Warning: Could not restore model gone/missing-model. Using fake/fake-model"
    private static let noMatch = #"Warning: No models match pattern "github-copilot/missing-model""#

    @Test func explicitSessionReportsDamagedFile() throws {
        let fixture = try PT2CLIDiagnosticsFixture()
        defer { fixture.remove() }
        let file = fixture.projectDir.resolvingSymlinksInPath().appendingPathComponent("damaged session.jsonl")
        let original = Data(#"{"type":"message","id":"orphan"}"#.utf8)
        try original.write(to: file)

        let result = try fixture.run(arguments: ["--print", "--session", file.path])

        #expect(result.status == 1)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.contains("Session file is not a valid pi session: \(file.path). Repair or delete the file."))
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func continueReportsDamagedFileAndResumesPreviousSession() throws {
        let fixture = try PT2CLIDiagnosticsFixture()
        defer { fixture.remove() }
        let saved = try fixture.makeSessionWithMissingModel()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: saved)
        let directory = URL(fileURLWithPath: saved).deletingLastPathComponent()
        let file = directory.appendingPathComponent("damaged.jsonl")
        let original = Data("incomplete session header".utf8)
        try original.write(to: file)

        let result = try fixture.run(arguments: ["--print", "--continue", "--session-dir", directory.path])

        #expect(result.status == 0)
        #expect(result.stdout == "hi\n")
        #expect(result.stderr.contains("Warning: Session file is not a valid pi session: \(file.path). Repair or delete the file."))
        #expect(try Data(contentsOf: file) == original)
    }

    // pi-mono v1.6.0 test/model-scope-session-replacement.test.ts
    @Test("reports unmatched enabledModels patterns once at startup, not again on new_session")
    func reportsUnmatchedEnabledModelsOnceAtStartup() throws {
        let fixture = try PT2CLIDiagnosticsFixture()
        defer { fixture.remove() }
        try fixture.writeSettings(enabledModels: ["fake/fake-model", "github-copilot/missing-model"])
        let result = try fixture.run(arguments: ["--mode", "rpc", "--no-session"]) { rpc in
            let response = try rpc.send("new_session")
            #expect((response["data"] as? [String: Any])?["cancelled"] as? Bool == false)
        }
        #expect(result.status == 0)
        #expect(result.stderr.split(separator: "\n").filter { $0 == Self.noMatch }.count == 1)
        let stdout = try result.protocolObjects()
        #expect(stdout.count == 1)
        #expect(stdout.first?["command"] as? String == "new_session")
    }

    // pi-mono v1.6.0 test/model-fallback-diagnostic.test.ts
    @Test("is written to stderr in RPC mode when switch_session falls back to another model")
    func writesModelFallbackToStderrOnRpcSwitchSession() throws {
        let fixture = try PT2CLIDiagnosticsFixture()
        defer { fixture.remove() }
        let savedSession = try fixture.makeSessionWithMissingModel()
        let result = try fixture.run(arguments: ["--mode", "rpc", "--no-session"]) { rpc in
            let response = try rpc.send("switch_session", fields: ["sessionPath": savedSession])
            #expect((response["data"] as? [String: Any])?["cancelled"] as? Bool == false)
        }
        #expect(result.status == 0)
        #expect(result.stderr.split(separator: "\n").filter { $0 == Self.fallback }.count == 1)
        #expect(!result.stdout.contains("Could not restore model"))
        let stdout = try result.protocolObjects()
        #expect(stdout.count == 1)
        #expect(stdout.first?["command"] as? String == "switch_session")
    }

    // pi-mono v1.6.0 main.ts:877–886,927–932 and modes/print-mode.ts:138–145.
    @Test(arguments: [false, true])
    func writesModelWarningsToStderrAtPrintStartup(json: Bool) throws {
        let fixture = try PT2CLIDiagnosticsFixture()
        defer { fixture.remove() }
        try fixture.writeSettings(enabledModels: ["github-copilot/missing-model"])
        let savedSession = try fixture.makeSessionWithMissingModel()
        let mode = json ? ["--mode", "json"] : ["--print"]
        let result = try fixture.run(arguments: mode + ["--session", savedSession])
        #expect(result.status == 0)
        #expect(result.stderr.split(separator: "\n").filter { $0 == Self.noMatch }.count == 1)
        #expect(result.stderr.split(separator: "\n").filter { $0 == Self.fallback }.count == 1)
        if json {
            let stdout = try result.protocolObjects()
            #expect(stdout.compactMap { $0["type"] as? String } == ["session"])
        } else {
            #expect(result.stdout == "hi\n")
        }
    }
}

struct PT2CLIDiagnosticsFixture {
    let root: URL
    let agentDir: URL
    let projectDir: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-pt2-cli-\(UUID())")
        agentDir = root.appendingPathComponent("agent")
        projectDir = root.appendingPathComponent("project")
        do {
            try FileManager.default.createDirectory(at: agentDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
            let models = """
            {"providers":{"fake":{"baseUrl":"http://127.0.0.1:9/v1","api":"openai-completions",
            "apiKey":"test","models":[{"id":"fake-model"}]}}}
            """
            try models.write(to: agentDir.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
            try writeSettings()
        } catch {
            remove()
            throw error
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func writeSettings(enabledModels: [String] = []) throws {
        let settings: [String: Any] = [
            "defaultProvider": "fake",
            "defaultModel": "fake-model",
            "enabledModels": enabledModels,
        ]
        try JSONSerialization.data(withJSONObject: settings)
            .write(to: agentDir.appendingPathComponent("settings.json"), options: .atomic)
    }

    func makeSessionWithMissingModel() throws -> String {
        let manager = SessionManager.create(projectDir.resolvingSymlinksInPath().path, root.appendingPathComponent("sessions").path)
        try manager.appendMessageChecked(.user(UserMessage(content: .text("hello"))))
        try manager.appendMessageChecked(.assistant(AssistantMessage(
            content: [.text(TextContent(text: "hi"))],
            api: .openAICompletions, provider: "gone", model: "missing-model",
            usage: Usage(input: 1, output: 1, cacheRead: 0, cacheWrite: 0, totalTokens: 2),
            stopReason: .stop
        )))
        return try #require(manager.getSessionFile())
    }

    func run(
        arguments: [String],
        commands: ((PT2CLIDiagnosticCommands) throws -> Void)? = nil
    ) throws -> PT2CLIDiagnosticTranscript {
        let binaryDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            binaryDir.appendingPathComponent("pi-coding-agent"),
            repo.appendingPathComponent(".build/debug/pi-coding-agent"),
            repo.appendingPathComponent(".build/out/Products/Debug/pi-coding-agent"),
        ]
        let process = Process()
        process.executableURL = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
        process.arguments = arguments + ["--offline", "--no-extensions", "--no-approve"]
        process.currentDirectoryURL = projectDir
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            ENV_AGENT_DIR: agentDir.path,
            "NO_COLOR": "1",
        ]
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        defer {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        let errorReader = TestPipeReader(stderr)
        let client = PT2CLIDiagnosticCommands(stdin: stdin.fileHandleForWriting, stdout: stdout.fileHandleForReading)
        try commands?(client)
        try stdin.fileHandleForWriting.close()
        let outputReader = TestPipeReader(stdout)
        guard exited.wait(timeout: .now() + 30) == .success else {
            throw RpcTestError(message: "Timed out waiting for CLI exit")
        }
        let output = client.readOutput + outputReader.wait()
        return PT2CLIDiagnosticTranscript(status: process.terminationStatus,
            stdout: String(decoding: output, as: UTF8.self),
            stderr: String(decoding: errorReader.wait(), as: UTF8.self))
    }
}

struct PT2CLIDiagnosticTranscript {
    let status: Int32
    let stdout: String
    let stderr: String

    func protocolObjects() throws -> [[String: Any]] {
        try stdout.split(separator: "\n").map { line in
            let json = try JSONSerialization.jsonObject(with: Data(line.utf8))
            let object = try #require(json as? [String: Any], "Unexpected stdout line: \(line)")
            _ = try #require(object["type"] as? String, "Missing protocol type: \(line)")
            return object
        }
    }
}

final class PT2CLIDiagnosticCommands {
    private let stdin: FileHandle
    private let stdout: FileHandle
    private var pendingOutput = Data()
    private var requestID = 0
    private(set) var readOutput = Data()

    init(stdin: FileHandle, stdout: FileHandle) {
        self.stdin = stdin
        self.stdout = stdout
    }

    func send(_ type: String, fields: [String: Any] = [:]) throws -> [String: Any] {
        requestID += 1
        let id = "request-\(requestID)"
        var json = fields
        json["type"] = type
        json["id"] = id
        var command = try JSONSerialization.data(withJSONObject: json)
        command.append(0x0A)
        try stdin.write(contentsOf: command)

        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while true {
            let line = try readLine(deadline: deadline)
            let decoded = try JSONSerialization.jsonObject(with: line)
            let response = try #require(decoded as? [String: Any])
            guard response["type"] as? String == "response", response["id"] as? String == id else { continue }
            try #require(response["command"] as? String == type)
            try #require(response["success"] as? Bool == true, "RPC command failed: \(response)")
            return response
        }
    }

    private func readLine(deadline: TimeInterval) throws -> Data {
        while pendingOutput.firstIndex(of: 0x0A) == nil {
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            var descriptor = pollfd(fd: stdout.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, Int32(remaining * 1_000)) > 0 else {
                throw RpcTestError(message: "Timed out waiting for an RPC response")
            }
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = Darwin.read(stdout.fileDescriptor, &bytes, bytes.count)
            guard count > 0 else {
                throw RpcTestError(message: "CLI stdout closed before the RPC response")
            }
            pendingOutput.append(contentsOf: bytes.prefix(count))
            readOutput.append(contentsOf: bytes.prefix(count))
        }
        let newline = pendingOutput.firstIndex(of: 0x0A)!
        let line = pendingOutput[..<newline]
        pendingOutput.removeSubrange(...newline)
        return line
    }
}
