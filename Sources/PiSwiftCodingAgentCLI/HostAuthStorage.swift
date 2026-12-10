import Foundation
import PiSwiftAI
import PiSwiftCodingAgent

private let hostGoogleAIUltraClientIdKey = "PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_ID"
private let hostGoogleAIUltraClientSecretKey = "PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_SECRET"

/// The host's own Google client, read once from the process environment.
/// The two variables are then removed from the environment, so that commands the agent
/// starts (shell tool, MCP servers, extensions) do not inherit the client secret.
private let processGoogleAIUltraClient: [String: String] = {
    var values: [String: String] = [:]
    for key in [hostGoogleAIUltraClientIdKey, hostGoogleAIUltraClientSecretKey] {
        if let value = ProcessInfo.processInfo.environment[key] { values[key] = value }
        unsetenv(key)
    }
    return values
}()

func makeHostAuthStorage(
    path: String = getAuthPath(),
    environment: [String: String]? = nil
) -> AuthStorage {
    let environment = environment ?? processGoogleAIUltraClient
    let storage = AuthStorage.create(path)
    if let id = environment[hostGoogleAIUltraClientIdKey], !id.isEmpty,
       let secret = environment[hostGoogleAIUltraClientSecretKey], !secret.isEmpty {
        storage.setGoogleAIUltraClient(GoogleAIUltraClient(clientId: id, clientSecret: secret))
    }
    return storage
}
