import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

private func withCT2Session(_ body: (SessionManager, URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ct2-resume-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let cwd = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
    let manager = SessionManager.create(cwd.path, root.appendingPathComponent("sessions").path,
                                        sessionId: "test-session")
    manager.appendMessage(.user(UserMessage(content: .text("saved"))))
    try body(manager, root)
}

@Suite("CT2 resume commands")
struct CT2ResumeCommandTests {
    @Test func defaultSessionDirectory() throws {
        try withCT2Session { manager, _ in
            #expect(formatResumeCommand(manager, stdoutIsTTY: true, defaultSessionDir: true)
                == "pi --session test-session")
        }
    }

    @Test func unquotedSafeSessionDirectory() throws {
        try withCT2Session { manager, root in
            #expect(formatResumeCommand(manager, stdoutIsTTY: true)
                == "pi --session-dir \(root.path)/sessions --session test-session")
        }
    }

    @Test func quotesSpacesAndSingleQuotes() throws {
        #expect(quoteIfNeeded("/tmp/custom pi sessions") == "'/tmp/custom pi sessions'")
        #expect(quoteIfNeeded("/tmp/custom pi's sessions") == "'/tmp/custom pi'\\''s sessions'")
    }

    @Test func includesNonDefaultAgentDirectory() throws {
        try withCT2Session { manager, root in
            #expect(formatResumeCommand(manager, stdoutIsTTY: true,
                agentDir: root.appendingPathComponent("custom-agent").path,
                defaultAgentDir: false, defaultSessionDir: false)
                == "pi --agent-dir \(root.path)/custom-agent --session-dir \(root.path)/sessions --session test-session")
        }
    }

    @Test func leavesOutAgentDirectoryThatNamesDefault() throws {
        try withCT2Session { manager, _ in
            #expect(formatResumeCommand(manager, stdoutIsTTY: true, defaultAgentDir: true,
                defaultSessionDir: true) == "pi --session test-session")
        }
    }

    @Test func omitsNonTTYInMemoryAndMissingFile() throws {
        try withCT2Session { manager, root in
            #expect(formatResumeCommand(manager, stdoutIsTTY: false) == nil)
            #expect(formatResumeCommand(SessionManager.inMemory(root.path), stdoutIsTTY: true) == nil)
            let file = try #require(manager.getSessionFile())
            try FileManager.default.removeItem(atPath: file)
            #expect(formatResumeCommand(manager, stdoutIsTTY: true) == nil)
        }
    }

    @Test func appendsTypedFlagsInSessionDirectory() throws {
        try withCT2Session { manager, _ in
            let command = try #require(programResumeCommand(manager, flags: ["-t", "read", "-e", "./ext.ts"],
                startupCwd: manager.getCwd()))
            #expect(command.argv.suffix(4) == ["-t", "read", "-e", "./ext.ts"])
            #expect(command.cwd == manager.getCwd())
        }
    }

    @Test func flagsDoNotChangePrintedCommand() throws {
        try withCT2Session { manager, _ in
            let before = formatResumeCommand(manager, stdoutIsTTY: true)
            _ = programResumeCommand(manager, flags: ["-t", "read"], startupCwd: manager.getCwd())
            #expect(formatResumeCommand(manager, stdoutIsTTY: true) == before)
        }
    }

    @Test func suppressesFlagsTypedInOtherDirectory() throws {
        try withCT2Session { manager, _ in
            #expect(programResumeCommand(manager, flags: ["-e", "./ext.ts"], startupCwd: "/tmp/elsewhere") == nil)
        }
    }

    @Test func permitsOtherDirectoryWithoutFlags() throws {
        try withCT2Session { manager, _ in
            let command = try #require(programResumeCommand(manager, flags: [], startupCwd: "/tmp/elsewhere"))
            #expect(command.cwd == manager.getCwd())
        }
    }
}
