import Foundation
import PiSwiftAI
import PiSwiftCodingAgent

struct NoninteractiveSessionActions: Sendable {
    private typealias SessionSetup = @Sendable (SessionManager) async -> Void

    // The runtime awaits rebind in the replacement task before it emits session_start.
    @TaskLocal private static var pendingSetup: LockedState<SessionSetup?>?

    weak var session: AgentSession?
    weak var runtime: AgentSessionRuntime?
    let reportDiagnostics: @Sendable () -> Void
    let reportError: @Sendable (String) -> Void

    static func prepareReplacement(_ next: AgentSession) async {
        guard let setup = pendingSetup?.withLock({ $0.take() }) else { return }
        await setup(next.sessionManager)
        next.refreshContext()
    }

    func newSession(_ options: HookNewSessionOptions?) async -> HookCommandResult {
        guard let runtime else { return HookCommandResult(cancelled: true) }
        do {
            let setup = options?.setup.map { LockedState<SessionSetup?>($0) }
            try await Self.$pendingSetup.withValue(setup) {
                _ = try await runtime.newSessionRebinding(NewSessionOptions(parentSession: options?.parentSession))
            }
            reportDiagnostics()
            return HookCommandResult(cancelled: false)
        } catch AgentSessionRuntimeError.switchCancelled {
            return HookCommandResult(cancelled: true)
        } catch {
            reportError(error.localizedDescription)
            return HookCommandResult(cancelled: true)
        }
    }

    func fork(_ entryId: String) async -> HookCommandResult {
        guard let runtime else { return HookCommandResult(cancelled: true) }
        do {
            try await Self.$pendingSetup.withValue(nil) {
                _ = try await runtime.forkRebinding(entryId)
            }
            reportDiagnostics()
            return HookCommandResult(cancelled: false)
        } catch AgentSessionRuntimeError.switchCancelled {
            return HookCommandResult(cancelled: true)
        } catch {
            reportError(error.localizedDescription)
            return HookCommandResult(cancelled: true)
        }
    }

    func switchSession(_ sessionPath: String, _ options: HookSwitchSessionOptions?) async -> HookCommandResult {
        guard let runtime else { return HookCommandResult(cancelled: true) }
        do {
            let next = try await Self.$pendingSetup.withValue(nil) {
                try await runtime.switchSessionRebinding(sessionPath)
            }
            reportDiagnostics()
            if let withSession = options?.withSession, let runner = next.hookRunner {
                await withSession(runner.createCommandContext())
            }
            return HookCommandResult(cancelled: false)
        } catch AgentSessionRuntimeError.switchCancelled {
            return HookCommandResult(cancelled: true)
        } catch {
            reportError(error.localizedDescription)
            return HookCommandResult(cancelled: true)
        }
    }

    func navigateTree(_ targetId: String, _ options: HookNavigateTreeOptions?) async -> HookCommandResult {
        guard let session else { return HookCommandResult(cancelled: true) }
        do {
            let result = try await session.navigateTreeChecked(
                targetId,
                summarize: options?.summarize ?? false,
                customInstructions: options?.customInstructions,
                replaceInstructions: options?.replaceInstructions,
                label: options?.label
            )
            return HookCommandResult(cancelled: result.cancelled)
        } catch {
            reportError(error.localizedDescription)
            return HookCommandResult(cancelled: true)
        }
    }

    func reload() async {
        guard let session else { return }
        do {
            let result = try await session.reloadWithExtensions()
            for error in result.errors {
                reportError(error.localizedDescription)
            }
            reportDiagnostics()
        } catch {
            reportError(error.localizedDescription)
        }
    }
}
