import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor @Suite("CT2 RPC dialog requests")
struct CT2RpcDialogTests {
    @Test func rpcRequestCarriesNoBlockedKind() async throws {
        let requests = LockedState<[[String: AnyCodable]]>([])
        let pending = PendingHookRequests()
        let context = RpcHookUIContext(output: RpcOutput(write: { request in
            requests.withLock { $0.append(request.mapValues(AnyCodable.init)) }
        }), pending: pending)
        let answer = Task { @MainActor in
            await context.select("Run project hooks?", ["Run", "Skip"],
                options: ExtensionUIDialogOptions(blockedKind: .permission))
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while requests.withLock({ $0.isEmpty }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let request = try #require(requests.withLock { $0.first })
        // v1.7.0 rpc-mode.ts has no blockedKind in hook_ui_request (CT2 report §4): the wire is the tag's.
        #expect(request["blockedKind"] == nil)
        let id = try #require(request["id"]?.value as? String)
        pending.resolve(id, response: ["value": AnyCodable("Run")])
        #expect(await answer.value == "Run")
    }
}
