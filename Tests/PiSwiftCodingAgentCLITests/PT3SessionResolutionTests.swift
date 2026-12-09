import Darwin
import Foundation
import PiSwiftAI
@testable import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

private struct PT3SessionsFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pt3-sessions-\(UUID())")
    var agentDir: URL { root.appendingPathComponent("agent") }
    var current: URL { root.appendingPathComponent("current") }
    var other: URL { root.appendingPathComponent("other") }
    var sessionDir: URL { root.appendingPathComponent("shared sessions") }

    func prepare() throws {
        for url in [agentDir, current, other, sessionDir] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
    }

    func save(_ id: String, cwd: URL) throws -> String {
        let manager = try SessionManager.create(cwd.path, sessionDir.path, sessionId: id)
        manager.appendMessage(.user(UserMessage(content: .text("saved \(id)"))))
        return try #require(manager.getSessionFile())
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private enum PT3SessionProcessError: Error { case timeout }

@Suite("PT3 session argument resolution")
struct PT3SessionResolutionTests {
    @Test(arguments: ["ct3-other-session", "ct3-oth"])
    func globalLookupUsesFlatCustomStorage(_ argument: String) async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        _ = try fixture.save("ct3-local", cwd: fixture.current)
        let path = try fixture.save("ct3-other-session", cwd: fixture.other)
        let result = await resolveSessionArgument(argument, cwd: fixture.current.path,
            sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path)
        #expect(result == .global(path: path, cwd: fixture.other.path))
    }

    @Test(.enabled(if: getSessionDirEnvironmentOverride() == nil), arguments: [false, true])
    func explicitCwdDefaultSearchesTheSelectedAgentProfile(throughSymlink: Bool) async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let sessionDir: URL
        if throughSymlink {
            let alias = fixture.root.appendingPathComponent("profile-link")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.agentDir)
            let referenceDir = fixture.root.appendingPathComponent("reference").path
            let reference = getDefaultSessionDir(cwd: fixture.current.path, agentDir: referenceDir)
            sessionDir = alias.appendingPathComponent("sessions").appendingPathComponent(URL(fileURLWithPath: reference).lastPathComponent)
            #expect(!FileManager.default.fileExists(atPath: sessionDir.path))
        } else {
            sessionDir = URL(fileURLWithPath: getDefaultSessionDir(cwd: fixture.current.path, agentDir: fixture.agentDir.path))
        }
        let otherDir = getDefaultSessionDir(cwd: fixture.other.path, agentDir: fixture.agentDir.path)
        let other = try SessionManager.create(fixture.other.path, otherDir, sessionId: "ct3-profile-session")
        other.appendMessage(.user(UserMessage(content: .text("saved"))))
        let path = try #require(other.getSessionFile())
        let result = await resolveSessionArgument("ct3-profile", cwd: fixture.current.path,
            sessionDir: sessionDir.path, agentDir: fixture.agentDir.path)
        guard case .global(let found, let sourceCwd) = result else {
            Issue.record("Expected a session from the selected profile")
            return
        }
        #expect(URL(fileURLWithPath: found).resolvingSymlinksInPath() == URL(fileURLWithPath: path).resolvingSymlinksInPath())
        #expect(sourceCwd == fixture.other.path)
    }

    @Test func pathArgumentOpensPathRelativeToCwd() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let path = try fixture.save("path-id", cwd: fixture.current)
        let relative = "../shared sessions/\(URL(fileURLWithPath: path).lastPathComponent)"
        let manager = try #require(try await openSessionArgument(relative, cwd: fixture.current.path,
            sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path,
            announce: { _ in Issue.record("Unexpected announcement") }, confirm: { _ in false }))
        #expect(manager.getSessionFile() == path)
    }

    @Test func exactLocalIdOpensLocalSession() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let path = try fixture.save("local-exact", cwd: fixture.current)
        let manager = try #require(try await openSessionArgument("local-exact", cwd: fixture.current.path,
            sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path,
            announce: { _ in Issue.record("Unexpected announcement") }, confirm: { _ in false }))
        #expect(manager.getSessionFile() == path)
    }

    @Test func localIdPrefixOpensLocalSession() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let path = try fixture.save("local-prefix-123", cwd: fixture.current)
        let manager = try #require(try await openSessionArgument("local-prefix", cwd: fixture.current.path,
            sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path,
            announce: { _ in Issue.record("Unexpected announcement") }, confirm: { _ in false }))
        #expect(manager.getSessionFile() == path)
    }

    @Test func globalIdYesForksIntoCurrentDirectory() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let source = try fixture.save("global-yes", cwd: fixture.other)
        var lines: [String] = [], prompt = ""
        let manager = try #require(try await openSessionArgument("global-yes", cwd: fixture.current.path,
            sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path,
            announce: { lines.append($0) }, confirm: { prompt = $0; return true }))
        #expect(lines == ["Session found in different project: \(fixture.other.path)"])
        #expect(prompt == "Fork this session into current directory?")
        #expect(manager.getCwd() == fixture.current.path)
        #expect(manager.getSessionFile() != source)
        #expect(manager.getSessionFile().map { FileManager.default.fileExists(atPath: $0) } == true)
    }

    @Test func globalPrefixFindsOtherProjectInDefaultAgentDirectory() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let directory = fixture.agentDir.appendingPathComponent("sessions")
            .appendingPathComponent(legacySessionFolderName(forCwd: fixture.other.path))
        let manager = try SessionManager.create(fixture.other.path, directory.path, sessionId: "remote-prefix-456")
        manager.appendMessage(.user(UserMessage(content: .text("saved"))))
        let path = try #require(manager.getSessionFile())
        let resolved = await resolveSessionArgument("remote-prefix", cwd: fixture.current.path,
            sessionDir: nil, agentDir: fixture.agentDir.path)
        guard case .global(let resolvedPath, let sourceCwd) = resolved else {
            Issue.record("Expected a global session")
            return
        }
        #expect(URL(fileURLWithPath: resolvedPath).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        #expect(sourceCwd == fixture.other.path)
    }

    @Test func cliOpensLegacySessionByIdAndWritesToTheSameFile() throws {
        let fixture = PT3SessionsFixture()
        try fixture.prepare()
        defer { fixture.remove() }
        let cwd = fixture.current.resolvingSymlinksInPath().path
        let directory = fixture.agentDir.appendingPathComponent("sessions")
            .appendingPathComponent(legacySessionFolderName(forCwd: cwd))
        let session = try SessionManager.create(cwd, directory.path, sessionId: "legacy-local")
        try session.appendMessageChecked(.user(UserMessage(content: .text("Saved before migration"))))
        let path = try #require(session.getSessionFile())
        let result = try runTestCLI(["--session", "legacy-local", "--name", "Resumed",
            "--mode", "rpc", "--offline", "--no-extensions", "--no-approve",
            "--provider", "openai", "--model", "gpt-4o-mini", "--api-key", "test-key"],
            agentDirectory: fixture.agentDir, workingDirectory: fixture.current,
            environmentOverrides: [ENV_CODING_AGENT_SESSION_DIR: ""])
        #expect(result.status == 0, "\(result.stderr)")
        #expect(try SessionManager.openValidated(path).getSessionName() == "Resumed")
    }

    @Test func globalIdNoAbortsWithoutFork() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let source = try fixture.save("global-no", cwd: fixture.other)
        var lines: [String] = [], prompt = ""
        let manager = try await openSessionArgument("global-no", cwd: fixture.current.path,
            sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path,
            announce: { lines.append($0) }, confirm: { prompt = $0; return false })
        #expect(manager == nil)
        #expect(prompt == "Fork this session into current directory?")
        #expect(lines == ["Session found in different project: \(fixture.other.path)", "Aborted."])
        #expect(FileManager.default.fileExists(atPath: source))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.sessionDir.path).count == 1)
    }

    @Test func missingIdReturnsNotFound() async throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        do {
            _ = try await openSessionArgument("absent-id", cwd: fixture.current.path,
                sessionDir: fixture.sessionDir.path, agentDir: fixture.agentDir.path,
                announce: { _ in Issue.record("Unexpected announcement") }, confirm: { _ in false })
            Issue.record("Expected not-found error")
        } catch let error as SessionArgumentError {
            #expect(error == .notFound("absent-id"))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.current.appendingPathComponent("absent-id").path))
    }

    @Test func synchronousManagerHelperNeverOpensAnIdAsAPath() throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        var args = Args()
        args.session = "bare-id"
        #expect(throws: SessionArgumentError.requiresResolution("bare-id")) {
            try createSessionManager(args, cwd: fixture.current.path, resumeSession: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.current.appendingPathComponent("bare-id").path))
    }

    @Test(arguments: ["missing", "no", "yes"])
    func cliReportsResolutionAndConfirmation(_ choice: String) throws {
        try checkCLIResolution(choice: choice, useEnvironment: false)
    }

    @Test(.enabled(if: getSessionDirEnvironmentOverride() == nil), arguments: [false, true])
    func cliResolvesEnvironmentDirectoryAndExplicitProfileDefault(explicitDefault: Bool) throws {
        try checkCLIResolution(choice: "no", useEnvironment: true, explicitDefault: explicitDefault)
    }

    private func checkCLIResolution(choice: String, useEnvironment: Bool, explicitDefault: Bool = false) throws {
        let fixture = PT3SessionsFixture(); try fixture.prepare(); defer { fixture.remove() }
        let directory = explicitDefault
            ? getDefaultSessionDir(cwd: fixture.other.path, agentDir: fixture.agentDir.path)
            : fixture.sessionDir.path
        if choice != "missing" {
            let manager = try SessionManager.create(fixture.other.path, directory, sessionId: "other-id")
            try manager.appendMessageChecked(.user(UserMessage(content: .text("saved"))))
        }
        let cli = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/out/Products/Debug/pi-coding-agent")
        let outputURL = fixture.root.appendingPathComponent("stdout")
        let errorURL = fixture.root.appendingPathComponent("stderr")
        try Data().write(to: outputURL)
        try Data().write(to: errorURL)
        let output = try FileHandle(forWritingTo: outputURL)
        let errors = try FileHandle(forWritingTo: errorURL)
        defer { try? output.close(); try? errors.close() }
        let input = Pipe()
        let process = Process()
        process.executableURL = cli
        process.arguments = ["--print", "--offline", "--no-extensions", "--no-approve",
            "--session", choice == "missing" ? "absent-id" : "other-id"]
        if explicitDefault {
            let cwd = fixture.current.resolvingSymlinksInPath().path
            process.arguments?.append(contentsOf: ["--session-dir", getDefaultSessionDir(cwd: cwd, agentDir: fixture.agentDir.path)])
        } else if !useEnvironment {
            process.arguments?.append(contentsOf: ["--session-dir", fixture.sessionDir.path])
        }
        process.currentDirectoryURL = fixture.current
        var environment = ProcessInfo.processInfo.environment
        environment[ENV_AGENT_DIR] = fixture.agentDir.path
        if useEnvironment { environment[ENV_CODING_AGENT_SESSION_DIR] = fixture.sessionDir.path }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let response = choice == "yes" ? "y\n" : "n\n"
        try input.fileHandleForWriting.write(contentsOf: Data(response.utf8))
        try input.fileHandleForWriting.close()
        if done.wait(timeout: .now() + 15) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            throw PT3SessionProcessError.timeout
        }
        let stdout = try String(contentsOf: outputURL, encoding: .utf8)
        let stderr = try String(contentsOf: errorURL, encoding: .utf8)
        if choice == "missing" {
            #expect(process.terminationStatus == 1)
            #expect(stderr.contains("No session found matching 'absent-id'"))
            #expect(!FileManager.default.fileExists(atPath: fixture.current.appendingPathComponent("absent-id").path))
        } else {
            #expect(stdout.contains("Session found in different project: \(fixture.other.path)"))
            #expect(stdout.contains("Fork this session into current directory? [y/N] "))
            let files = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasSuffix(".jsonl") }
            if choice == "no" {
                #expect(process.terminationStatus == 0)
                #expect(stdout.contains("Aborted."))
                #expect(files.count == 1)
            } else {
                #expect(!stdout.contains("Aborted."))
                #expect(files.count == 2)
            }
        }
    }
}
