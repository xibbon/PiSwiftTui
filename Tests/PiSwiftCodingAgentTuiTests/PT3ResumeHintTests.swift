import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor
@Suite("PT3 resume hint")
struct PT3ResumeHintTests {
    @Test func formatsDefaultAndCustomSessionDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pt3-hint-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("project")
        let agentDir = root.appendingPathComponent("agent")
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let safePath = "--" + cwd.path.replacingOccurrences(of: "/", with: "-") + "--"
        let defaultDir = agentDir.appendingPathComponent("sessions").appendingPathComponent(safePath)
        let normal = SessionManager.create(cwd.path, defaultDir.path, sessionId: "normal")
        normal.appendMessage(.user(UserMessage(content: .text("saved"))))
        #expect(formatResumeCommand(normal, stdoutIsTTY: true, agentDir: agentDir.path) == "pi --session normal")
        #expect(resumeHintText(normal, stdoutIsTTY: true, useColor: true, agentDir: agentDir.path)
            == "\u{001B}[2mTo resume this session:\u{001B}[22m\npi --session normal\n")

        let customDir = root.appendingPathComponent("custom session's dir")
        let custom = SessionManager.create(cwd.path, customDir.path, sessionId: "custom")
        custom.appendMessage(.user(UserMessage(content: .text("saved"))))
        let quoted = quoteIfNeeded(customDir.path)
        #expect(formatResumeCommand(custom, stdoutIsTTY: true, agentDir: agentDir.path)
            == "pi --session-dir \(quoted) --session custom")
        #expect(resumeHintText(custom, stdoutIsTTY: true, useColor: false, agentDir: agentDir.path)
            == "To resume this session:\npi --session-dir \(quoted) --session custom\n")
    }

    @Test func omitsHintForInMemoryMissingFileAndNonTTY() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pt3-hint-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let memory = SessionManager.inMemory(root.path)
        #expect(resumeHintText(memory, stdoutIsTTY: true, agentDir: root.path) == nil)
        let stored = SessionManager.create(root.path, root.appendingPathComponent("sessions").path)
        #expect(resumeHintText(stored, stdoutIsTTY: true, agentDir: root.path) == nil)
        stored.appendMessage(.user(UserMessage(content: .text("saved"))))
        #expect(resumeHintText(stored, stdoutIsTTY: false, agentDir: root.path) == nil)
        let file = try #require(stored.getSessionFile())
        try FileManager.default.removeItem(atPath: file)
        #expect(resumeHintText(stored, stdoutIsTTY: true, agentDir: root.path) == nil)
    }
}
