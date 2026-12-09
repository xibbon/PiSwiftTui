import Foundation
import Testing

@Suite final class ModelCommandTests {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-model-command-\(UUID())")

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    // v1.8.0 credential-print.test.ts:41–53
    @Test func modelOnlyPrintUsesEnvironmentKey() throws {
        let model = ["--model", "openai/gpt-5.5"]
        let environment = ["OPENAI_API_KEY": "env-test-key"]
        let key = try runTestCLI(["auth", "print-api-key"] + model, agentDirectory: directory,
                                 environmentOverrides: environment)
        #expect(key.status == 0)
        #expect(key.stdout == "env-test-key\n")
        #expect(key.stderr.isEmpty)
        let bearer = try runTestCLI(["auth", "print-bearer-token"] + model, agentDirectory: directory,
                                    environmentOverrides: environment)
        #expect(bearer.status == 1)
        #expect(bearer.stdout.isEmpty)
        #expect(bearer.stderr == "Error: No usable OAuth bearer token is configured\n")
    }

    @Test func modelOnlyPrintUsesModelsFileKey() throws {
        let config = """
        {"providers":{"local":{"baseUrl":"https://example.invalid","api":"openai-completions",
        "apiKey":"file-test-key","models":[{"id":"private-model"}]}}}
        """
        try config.write(to: directory.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        let key = try runTestCLI(["auth", "print-api-key", "--model", "private-model:high"], agentDirectory: directory)
        #expect(key.status == 0)
        #expect(key.stdout == "file-test-key\n")
        #expect(key.stderr.isEmpty)
    }

    @Test(arguments: [false, true])
    func printUsesSelectedModelHeader(explicitProvider: Bool) throws {
        let config = """
        {"providers":{"anthropic":{"api":"anthropic-messages","baseUrl":"https://example.invalid",
        "models":[{"id":"first-test-model","headers":{"Authorization":"Bearer first-token"}},
        {"id":"second-test-model","headers":{"Authorization":"Bearer second-token"}}]}}}
        """
        try config.write(to: directory.appendingPathComponent("models.json"), atomically: true, encoding: .utf8)
        let options = explicitProvider ? ["--provider", "anthropic"] : []
        let key = try runTestCLI(["auth", "print-api-key", "--model", "second-test-model"] + options,
                                 agentDirectory: directory, environmentOverrides: ["ANTHROPIC_AUTH_TOKEN": "provider-token"])
        #expect(key.status == 0)
        #expect(key.stdout == "second-token\n")
        #expect(key.stderr.isEmpty)
    }

    @Test func bearerPrintDefaultsToThirtyMinutes() throws {
        let expires = Date().addingTimeInterval(20 * 60).timeIntervalSince1970 * 1_000
        let auth = #"{"openai":{"type":"oauth","access":"short-test-token","expires":\#(expires)}}"#
        try auth.write(to: directory.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
        let command = ["auth", "print-bearer-token", "--model", "openai/gpt-5.5"]
        let rejected = try runTestCLI(command, agentDirectory: directory)
        #expect(rejected.status == 1)
        #expect(rejected.stdout.isEmpty)
        #expect(rejected.stderr == "Error: No usable OAuth bearer token is configured\n")
        let accepted = try runTestCLI(command + ["--min-expiry", "10m"], agentDirectory: directory)
        #expect(accepted.status == 0)
        #expect(accepted.stdout == "short-test-token\n")
        #expect(accepted.stderr.isEmpty)
    }

    @Test(arguments: [false, true])
    func settingsAndModelsWarningsPrecedeModelTable(filtered: Bool) throws {
        for file in ["models.json", "settings.json"] {
            try "{".write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        let filter = filtered ? ["gpt-5.5"] : []
        let result = try runTestCLI(["--offline", "--list-models"] + filter, agentDirectory: directory,
                                    environmentOverrides: ["OPENAI_API_KEY": "table-test-key"], mergeOutput: true)
        #expect(result.status == 0)
        let output = result.stdout
        let settings = try #require(output.range(of: "Warning: Invalid settings file"))
        let models = try #require(output.range(of: "Warning: models.json error:"))
        let table = try #require(output.range(of: "provider  "))
        #expect(settings.lowerBound < models.lowerBound)
        #expect(models.lowerBound < table.lowerBound)
        #expect(output.components(separatedBy: "Warning: models.json error:").count == 2)
        #expect(output.contains("gpt-5.5"))
    }
}
