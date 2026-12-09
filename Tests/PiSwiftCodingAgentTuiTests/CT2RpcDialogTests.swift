import Foundation
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor @Suite("CT2 RPC dialog requests")
struct CT2RpcDialogTests {
    @Test func timeoutAndSignalClearPendingRequests() async throws {
        let requests = LockedState<[[String: AnyCodable]]>([])
        let pending = PendingHookRequests()
        let context = RpcHookUIContext(output: RpcOutput(write: { request in
            requests.withLock { $0.append(request.mapValues(AnyCodable.init)) }
        }), pending: pending)
        let timed = Task { await context.confirm("Allow?", "Run?", options: ExtensionUIDialogOptions(timeout: 50)) }
        let timedDeadline = ContinuousClock.now + .seconds(2)
        while requests.withLock({ $0.isEmpty }) && ContinuousClock.now < timedDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let timedID = try #require(requests.withLock { $0.first?["id"]?.value as? String })
        try await Task.sleep(for: .milliseconds(200))
        let timeoutCleared = !pending.contains(timedID)
        pending.resolve(timedID, response: ["cancelled": AnyCodable(true)])
        #expect(!(await timed.value))
        #expect(timeoutCleared)

        let signal = CancellationToken()
        let answer = Task { await context.select("Pick", ["A"], options: ExtensionUIDialogOptions(signal: signal)) }
        let signalDeadline = ContinuousClock.now + .seconds(2)
        while requests.withLock({ $0.count < 2 }) && ContinuousClock.now < signalDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let signalledID = try #require(requests.withLock { $0.last?["id"]?.value as? String })
        signal.cancel()
        try await Task.sleep(for: .milliseconds(50))
        let signalCleared = !pending.contains(signalledID)
        pending.resolve(signalledID, response: ["cancelled": AnyCodable(true)])
        #expect(await answer.value == nil)
        #expect(signalCleared)

        // 3 s, not 1 s: this @MainActor test can wait for the main actor for more than 1 s when the
        // suite runs in parallel; the answer must arrive before the timeout.
        let answered = Task { await context.input("Name", nil, options: ExtensionUIDialogOptions(timeout: 3000)) }
        let answerDeadline = ContinuousClock.now + .seconds(2)
        while requests.withLock({ $0.count < 3 }) && ContinuousClock.now < answerDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let answeredID = try #require(requests.withLock { $0.last?["id"]?.value as? String })
        pending.resolve(answeredID, response: ["value": AnyCodable("Ada")])
        #expect(await answered.value == "Ada")
        try await Task.sleep(for: .milliseconds(3100))
        #expect(!pending.contains(answeredID))

        let cancelled = CancellationToken()
        cancelled.cancel()
        #expect(await context.confirm("Late", "Cancel?", options: ExtensionUIDialogOptions(signal: cancelled)) == false)
        #expect(requests.withLock { $0.count } == 3)
    }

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
