import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

// Upstream v1.4.0 interactive-mode.ts:6064-6082, finishAuthentication.
@MainActor @Suite(.serialized) struct PostLoginDefaultModelTests {
    private func makeMode(provider: String, ids: [String]) -> (AgentSession, InteractiveMode, CustomEditor) {
        let registry = loginTestRegistry()
        registry.registerProvider(HookProviderConfig(provider: provider, api: .openAIResponses,
            baseUrl: "https://example.invalid", name: "H1 Provider",
            models: ids.map { HookProviderModel(id: $0) }), sourceId: "h1-login")
        let session = t3aSession(registry: registry)
        let editor = CustomEditor(theme: getEditorTheme(), keybindings: KeybindingsManager.create())
        return (session, InteractiveMode(session: session, tui: TUI(terminal: ToolTestTerminal()), editor: editor), editor)
    }

    private func waitFor(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    private func login(_ mode: InteractiveMode, provider: String, prompt: String) async {
        let login = Task { await mode.handleLoginCommand(provider) }
        #expect(await waitFor { mode.editorContainer.map { toolTestText($0).contains(prompt) } ?? false })
        mode.editorContainer?.children.first?.handleInput("h1-test-key")
        mode.editorContainer?.children.first?.handleInput("\r")
        await login.value
    }

    private func chat(_ mode: InteractiveMode) -> String {
        toolTestText(mode.chatContainer, width: 400)
    }

    @Test func modelCompletionUpdatesAfterLoginAndLogout() async throws {
        let id = "ct1-auth-model"
        let provider = "ct1-auth-provider"
        let (session, mode, _) = makeMode(provider: provider, ids: [id])
        defer { session.dispose() }
        let completion = CombinedAutocompleteProvider(commands: [mode.modelSlashCommand()])
        let line = "/model " + id
        func values() -> [String]? {
            completion.getSuggestions(lines: [line], cursorLine: 0, cursorCol: line.count)?.items.map(\.value)
        }

        #expect(values() == nil)
        await login(mode, provider: provider, prompt: "Enter API key")
        #expect(values() == ["\(provider)/\(id)"])

        await mode.handleEditorSubmit("/logout")
        let selector = try #require(mode.editorContainer?.children.first as? OAuthSelectorComponent)
        selector.handleInput("\r")
        try #require(await waitFor { chat(mode).contains("Removed stored API key for H1 Provider.") })
        #expect(values() == nil)
    }

    @Test func loginWithoutConfiguredDefaultNamesProviderBeforeCheckingModels() async {
        // Check both catalogs. An empty catalog must still report the missing default first.
        for ids in [[], ["other-model"]] {
            let (session, mode, editor) = makeMode(provider: "h1-no-default", ids: ids)
            defer { session.dispose() }
            await login(mode, provider: "h1-no-default", prompt: "Enter API key")
            let expected = "Saved API key for H1 Provider, but no default model is configured for provider \"h1-no-default\". Use /model to select a model."
            #expect(await waitFor { chat(mode).contains(expected) })
            #expect(!chat(mode).contains("no models are available"))
            #expect(await session.modelRegistry.authStorage.getApiKey("h1-no-default") == "h1-test-key")
            #expect(mode.editorContainer?.children.first === editor)
        }
    }

    @Test func loginWithDefaultAndEmptyCatalogKeepsNoModelsMessage() async {
        let (session, mode, editor) = makeMode(provider: "groq", ids: [])
        defer { session.dispose() }
        await login(mode, provider: "groq", prompt: "Enter Groq API key")
        let expected = "Saved API key for H1 Provider, but no models are available for that provider. Use /model to select a model."
        #expect(await waitFor { chat(mode).contains(expected) })
        #expect(mode.editorContainer?.children.first === editor)
    }

    @Test func loginWithUnavailableDefaultNamesExpectedModelId() async {
        let (session, mode, editor) = makeMode(provider: "groq", ids: ["other-model"])
        defer { session.dispose() }
        await login(mode, provider: "groq", prompt: "Enter Groq API key")
        let expected = "Saved API key for H1 Provider, but its default model \"openai/gpt-oss-120b\" is not available. Use /model to select a model."
        #expect(await waitFor { chat(mode).contains(expected) })
        #expect(mode.editorContainer?.children.first === editor)
    }

    @Test func defaultModelSelectionFailureIncludesActionErrorAndModelHint() async throws {
        let (session, mode, _) = makeMode(provider: "h1-selection-failure", ids: ["default"])
        defer { session.dispose() }
        let model = try #require(session.modelRegistry.find("h1-selection-failure", "default"))
        // Call the shared application step with no credentials to make the real setModel throw.
        await mode.applyPostLoginDefaultModel(model, session: session, actionLabel: "Logged in to H1 Provider")
        let expected = "Logged in to H1 Provider, but selecting its default model failed: No API key for h1-selection-failure/default. Use /model to select a model."
        #expect(chat(mode).contains(expected))
        #expect(session.agent.state.model.provider == "test")
        #expect(session.agent.state.model.id == "selected")
    }
}

extension PostLoginDefaultModelTests {
    @Test func deferredLoginReportsStatusAndRefreshWarnings() async {
        struct RefreshFailure: LocalizedError {
            var errorDescription: String? { "catalog failed" }
        }
        for (index, text) in [
            "its model catalog refresh timed out; using cached models.",
            "its model catalog could not be refreshed; using cached models.",
            "its model catalog could not be refreshed: catalog failed",
        ].enumerated() {
            let (session, mode, _) = makeMode(provider: "groq", ids: [])
            defer { session.dispose() }
            let status = "Saved API key for H1 Provider. Credentials saved to \(getAuthPath())"
            mode.refreshAuthCatalog = { [unowned mode] _, _ in
                #expect(chat(mode).contains("\(status). Refreshing model catalog…"))
                if index == 2 { throw RefreshFailure() }
                let result = ModelsRefreshResult(aborted: index == 0, errors: index == 1 ? ["groq": RefreshFailure()] : [:])
                return BoundedCatalogRefreshOutcome(result: result, timedOut: index == 0)
            }
            await login(mode, provider: "groq", prompt: "Enter Groq API key")
            #expect(await waitFor { chat(mode).contains("Warning: Saved API key for H1 Provider, but \(text)") })
            if index != 2 {
                #expect(await waitFor { chat(mode).contains("no models are available for that provider") })
                #expect(chat(mode).split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == status })
            }
        }
    }
}

extension PostLoginDefaultModelTests {
    @Test func savedKeyConfirmsWriteBeforeApplyingDefault() async {
        let model = "openai/gpt-oss-120b"
        let (session, mode, _) = makeMode(provider: "groq", ids: [model])
        defer { session.dispose() }
        let saved = "Saved API key for H1 Provider. Credentials saved to \(getAuthPath())"
        mode.refreshAuthCatalog = { [unowned mode] _, _ in
            #expect(chat(mode).contains(saved))
            return BoundedCatalogRefreshOutcome(result: ModelsRefreshResult(aborted: false), timedOut: false)
        }
        await login(mode, provider: "groq", prompt: "Enter Groq API key")
        let selected = "Saved API key for H1 Provider. Selected \(model). Credentials saved to \(getAuthPath())"
        #expect(await waitFor { chat(mode).contains(selected) })
        #expect(chat(mode).contains(saved))
    }
}
