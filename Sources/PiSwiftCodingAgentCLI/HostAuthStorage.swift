import Foundation
import PiSwiftAI
import PiSwiftCodingAgent

func makeHostAuthStorage(
    path: String = getAuthPath(),
    environment: [String: String] = ProcessInfo.processInfo.environment
) -> AuthStorage {
    let storage = AuthStorage.create(path)
    if let id = environment["PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_ID"], !id.isEmpty,
       let secret = environment["PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_SECRET"], !secret.isEmpty {
        storage.setGoogleAIUltraClient(GoogleAIUltraClient(clientId: id, clientSecret: secret))
    }
    return storage
}
