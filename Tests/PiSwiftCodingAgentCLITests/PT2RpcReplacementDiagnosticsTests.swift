import Foundation
import Testing

@Test("writes a diagnostic that first appears on new_session to stderr once")
func rpcReplacementDiagnostic() throws {
    let fixture = try PT2CLIDiagnosticsFixture()
    defer { fixture.remove() }
    try fixture.writeSettings(enabledModels: ["fake/fake-model"])
    let transcript = try fixture.run(arguments: ["--mode", "rpc", "--no-session"]) { rpc in
        _ = try rpc.send("new_session")
        try fixture.writeSettings(enabledModels: ["fake/fake-model", "github-copilot/missing-model"])
        _ = try rpc.send("new_session")
        _ = try rpc.send("new_session")
    }
    let warning = #"Warning: No models match pattern "github-copilot/missing-model""#
    #expect(transcript.status == 0)
    #expect(transcript.stderr.components(separatedBy: warning).count - 1 == 1)
    #expect(!transcript.stdout.contains("No models match pattern"))
    let lines = try transcript.protocolObjects()
    #expect(lines.count == 3)
    for line in lines {
        #expect(line["type"] as? String == "response")
        #expect(line["command"] as? String == "new_session")
        #expect(line["success"] as? Bool == true)
    }
}
