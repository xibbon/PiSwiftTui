import Darwin
import Foundation
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentCLI

private final class PT3PickerExitBundleMarker {}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["PI_PT3_PICKER_FIXTURE"] != nil))
func pt3PickerExitFixture() async throws {
    let mode = try #require(ProcessInfo.processInfo.environment["PI_PT3_PICKER_FIXTURE"])
    let directory = try #require(ProcessInfo.processInfo.environment["PI_PT3_PICKER_DIR"])
    let settings = SettingsManager.inMemory()
    if mode == "config" {
        await selectConfig(resolvedPaths: ResolvedPaths(), settingsManager: settings, cwd: directory,
            agentDir: directory, projectTrusted: false, prepareTheme: { _ in })
    } else {
        _ = await selectSession(settingsManager: settings, projectTrusted: false,
            currentSessionsLoader: { _ in [] }, allSessionsLoader: { _ in [] })
    }
    let marker = Array("PT3-PICKER-CONTINUED\n".utf8)
    marker.withUnsafeBytes { bytes in
        if let base = bytes.baseAddress { _ = Darwin.write(STDOUT_FILENO, base, bytes.count) }
    }
}

@Suite("PT3 startup picker exit", .serialized)
struct PT3PickerExitTests {
    @Test("startup picker restores terminal before returning", .timeLimit(.minutes(1)), arguments: ["config", "resume"])
    func pickerRestorePrecedesContinuation(_ mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pt3-picker-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = directory.appendingPathComponent("output")
        try Data().write(to: outputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }

        var master: Int32 = -1
        var slave: Int32 = -1
        try #require(openpty(&master, &slave, nil, nil, nil) == 0)
        defer { close(master); close(slave) }
        for descriptor in [master, slave] {
            let flags = fcntl(descriptor, F_GETFD)
            try #require(flags >= 0 && fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) == 0)
        }
        let process = Process()
        let runner = URL(fileURLWithPath: CommandLine.arguments[0])
        try #require(runner.lastPathComponent == "swiftpm-testing-helper")
        let binary = try #require(Bundle(for: PT3PickerExitBundleMarker.self).executableURL)
        process.executableURL = runner
        process.arguments = ["--test-bundle-path", binary.path, "--testing-library", "swift-testing", "--filter", "pt3PickerExitFixture"]
        var environment = ProcessInfo.processInfo.environment
        for key in ["TMUX", "STY", "ZELLIJ", "PI_TUI_WRITE_LOG"] { environment.removeValue(forKey: key) }
        environment["PI_PT3_PICKER_FIXTURE"] = mode
        environment["PI_PT3_PICKER_DIR"] = directory.path
        environment["TERM"] = "xterm-256color"
        environment["PI_OFFLINE"] = "1"
        environment["PI_PROGRAM_STATUS"] = "0"
        process.environment = environment
        process.standardInput = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() } }

        let deadline = ContinuousClock.now + .seconds(15)
        var text = ""
        let heading = mode == "config" ? "Global Resources" : "Resume Session"
        while ContinuousClock.now < deadline && process.isRunning {
            text = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
            if text.contains(heading) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(text.contains(heading), "Picker did not render")
        var escape = UInt8(0x1B)
        try #require(Darwin.write(master, &escape, 1) == 1)
        while process.isRunning && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!process.isRunning, "Picker did not close")
        text = String(decoding: try Data(contentsOf: outputURL), as: UTF8.self)
        #expect(process.terminationReason == .exit && process.terminationStatus == 0, "\(text)")
        let marker = try #require(text.range(of: "PT3-PICKER-CONTINUED\n"), "\(text)")
        let before = String(text[..<marker.lowerBound])
        let after = String(text[marker.upperBound...])
        for reset in ["\u{001B}[?2004l", "\u{001B}[?25h"] {
            #expect(before.contains(reset), "Missing reset \(reset): \(text)")
            #expect(!after.contains(reset), "Late reset \(reset): \(text)")
        }
        if before.contains("\u{001B}[>3u") {
            #expect(before.contains("\u{001B}[<u"))
            #expect(!after.contains("\u{001B}[<u"))
        }
    }
}
