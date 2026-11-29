import Darwin
import Foundation
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

private enum ModelsDiagnosticProcessError: Error { case timeout }

// Waits with Task.sleep: a blocking Thread.sleep loop in parallel async tests starves the cooperative
// thread pool, and then other process tests (StdoutCleanlinessTests RPC startup) time out.
private func waitForExit(_ process: Process, seconds: Double) async -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
    while process.isRunning {
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private func runWithInvalidModelsJson(_ arguments: [String], input: String = "") async throws -> (String, String) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ct1a-models-\(UUID())")
    let agent = root.appendingPathComponent("agent")
    let project = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let invalid = #"{"providers":{"local":{"baseUrl":"http://127.0.0.1:9/v1","api":"openai-completions","apiKey":"test","models":[{"id":"local-model","contextWindow":"32000"}]}}}"#
    try invalid.write(to: agent.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)

    let binaryDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).deletingLastPathComponent()
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let binary = try #require([
        binaryDirectory.appendingPathComponent("pi-coding-agent"),
        repo.appendingPathComponent(".build/debug/pi-coding-agent"),
        repo.appendingPathComponent(".build/out/Products/Debug/pi-coding-agent"),
    ].first { FileManager.default.isExecutableFile(atPath: $0.path) })
    let process = Process()
    process.executableURL = binary
    process.arguments = arguments + ["--offline", "--approve", "--no-extensions", "--no-skills",
                                     "--no-prompt-templates", "--nc"]
    process.currentDirectoryURL = project
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "PI_CODING_AGENT_DIR": agent.path,
                           "PI_OFFLINE": "1", "NO_COLOR": "1", "PI_HYPERLINKS": "0"]
    let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    let outputReader = TestPipeReader(stdout)
    let errorReader = TestPipeReader(stderr)
    stdin.fileHandleForWriting.write(Data(input.utf8))
    try stdin.fileHandleForWriting.close()
    if !(await waitForExit(process, seconds: 20)) {
        // Keep a sample before ending a hung helper, as required by the work order.
        let sampler = Process()
        sampler.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        sampler.arguments = [String(process.processIdentifier), "2"]
        sampler.standardOutput = FileHandle.nullDevice
        sampler.standardError = FileHandle.nullDevice
        try? sampler.run()
        _ = await waitForExit(sampler, seconds: 10)
        kill(process.processIdentifier, SIGKILL)
        _ = await waitForExit(process, seconds: 10)
        throw ModelsDiagnosticProcessError.timeout
    }
    // No waitUntilExit(): the child has already exited, and waitUntilExit() can wait on the run loop
    // forever after an exit it missed (the M3DiskRefreshLockTests hang, follow-ups §24).
    return (String(decoding: outputReader.wait(), as: UTF8.self),
            String(decoding: errorReader.wait(), as: UTF8.self))
}

// v1.7.0 models-json-error-diagnostic.test.ts: stderr once in print, JSON, RPC, and --list-models.
@Suite("models.json error diagnostic", .serialized)
struct ModelsJsonErrorDiagnosticTests {
    // v1.7.0 main.ts:969-1011: interactive mode keeps warnings in its display.
    @Test func interactiveModeReceivesOneWarning() throws {
        let agent = FileManager.default.temporaryDirectory.appendingPathComponent("ct1a-interactive-\(UUID())")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: agent) }
        try "{ invalid".write(to: agent.appendingPathComponent("models.json"),
                              atomically: true, encoding: .utf8)
        let registry = ModelRegistry(AuthStorage.inMemory(), agent.path,
                                     modelsStore: FileModelsStore(agent.appendingPathComponent("models-store.json").path),
                                     networkEnabled: false)
        let warning = try #require(modelsJsonDiagnostic(registry))
        let disposition = startupDiagnosticDisposition(startup: [], runtime: [warning], isInteractive: true)
        #expect(warning.type == "warning")
        #expect(warning.message.hasPrefix("models.json error:"))
        #expect(disposition.diagnostics.map(\.message) == [warning.message])
        #expect(disposition.shouldPrint == false)
    }

    @Test func printModeReportsWarningOnce() async throws {
        let (_, error) = try await runWithInvalidModelsJson(["--print", "--model", "local/local-model", "hi"])
        #expect(error.components(separatedBy: "Warning: models.json error:").count == 2)
        #expect(error.contains("contextWindow"))
    }

    @Test func jsonModeKeepsWarningOffStdout() async throws {
        let (output, error) = try await runWithInvalidModelsJson(["--mode", "json", "--model", "local/local-model", "hi"])
        #expect(error.components(separatedBy: "Warning: models.json error:").count == 2)
        #expect(!output.contains("models.json error"))
    }

    @Test func rpcModeKeepsWarningOffStdout() async throws {
        let (output, error) = try await runWithInvalidModelsJson(["--mode", "rpc", "--no-session"],
            input: #"{"id":"1","type":"get_state"}"# + "\n")
        #expect(error.components(separatedBy: "Warning: models.json error:").count == 2)
        #expect(!output.contains("models.json error"))
    }

    @Test func listModelsReportsWarningOnceBeforeList() async throws {
        let (output, error) = try await runWithInvalidModelsJson(["--list-models"])
        #expect(error.components(separatedBy: "Warning: models.json error:").count == 2)
        #expect(error.contains("contextWindow"))
        #expect(output.contains("provider"))
    }
}
