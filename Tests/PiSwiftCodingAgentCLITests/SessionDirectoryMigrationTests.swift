import Foundation
import Testing

@Suite("Session directory migration command")
struct SessionDirectoryMigrationTests {
    @Test func explicitAgentDirectorySelectsTheProfileAndReportsConflicts() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("session-migration-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("profile")
        let sessions = profile.appendingPathComponent("sessions")
        let unused = root.appendingPathComponent("unused")
        func save(_ folder: String, cwd: String) throws -> URL {
            let directory = sessions.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("session.jsonl")
            let header: [String: Any] = ["type": "session", "version": 3, "id": "session",
                "timestamp": "2024-01-01T00:00:00.000Z", "cwd": cwd]
            var data = try JSONSerialization.data(withJSONObject: header)
            data.append(10)
            try data.write(to: path)
            return path
        }
        let old = try save("---project--", cwd: "/project")
        let conflict = try save("---conflict--", cwd: "/conflict")
        _ = try save("--conflict--", cwd: "/conflict")
        let arguments = ["--agent-dir", profile.path, "--migrate-session-dirs"]
        let result = try runTestCLI(arguments, agentDirectory: unused)
        #expect(result.status == 0)
        #expect(result.stdout.contains("Files moved: 1"))
        #expect(result.stdout.contains("Conflicts skipped: 1"))
        #expect(result.stdout.contains(conflict.path))
        #expect(result.stdout.contains("Parent links rewritten: 0"))
        #expect(result.stdout.contains("Folders removed: 1"))
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: sessions.appendingPathComponent("--project--/session.jsonl").path))
        #expect(FileManager.default.fileExists(atPath: conflict.path))
        #expect(!FileManager.default.fileExists(atPath: unused.path))
    }

    @Test func migrationFailureReturnsOne() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("session-migration-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("sessions"))
        let result = try runTestCLI(["--migrate-session-dirs"], agentDirectory: root)
        #expect(result.status == 1)
        #expect(!result.stderr.isEmpty)
    }
}
