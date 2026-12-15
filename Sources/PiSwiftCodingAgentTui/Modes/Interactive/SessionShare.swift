import Foundation
import MiniTui
import PiSwiftAI
import PiSwiftCodingAgent

struct SessionShareDependencies: Sendable {
    var runGH: @Sendable ([String], CancellationToken) async throws -> ExecResult
    var exportHTML: @MainActor @Sendable (AgentSession, String, String) async throws -> Void
    var resolveRadiusToken: @MainActor @Sendable (AgentSession) async -> String?
    var uploadRadius: @Sendable (Data, String, CancellationToken) async throws -> String

    init(
        runGH: @escaping @Sendable ([String], CancellationToken) async throws -> ExecResult = { arguments, token in
            try await execCommand("gh", arguments, FileManager.default.currentDirectoryPath, ExecOptions(signal: token))
        },
        exportHTML: @escaping @MainActor @Sendable (AgentSession, String, String) async throws -> Void = { session, path, themeName in
            _ = try await session.exportToHtml(path, themeName: themeName)
        },
        resolveRadiusToken: @escaping @MainActor @Sendable (AgentSession) async -> String? = { session in
            await session.modelRegistry.getApiKeyForProvider(RADIUS_PROVIDER_ID, minimumOAuthValidityMs: 5 * 60_000)
        },
        uploadRadius: @escaping @Sendable (Data, String, CancellationToken) async throws -> String = { jsonlData, token, signal in
            try await uploadRadiusSessionArtifact(jsonlData: jsonlData, token: token, signal: signal)
        }
    ) {
        self.runGH = runGH
        self.exportHTML = exportHTML
        self.resolveRadiusToken = resolveRadiusToken
        self.uploadRadius = uploadRadius
    }
}

/// Add presentation metadata to an exported branch without changing the saved session.
func createShareTrailingEntries(session: AgentSession, parentId: String?, timestamp: String) -> [[String: AnyCodable]] {
    let tools = session.agent.state.tools.map { tool in
        ["name": AnyCodable(tool.name), "description": AnyCodable(tool.description),
         "parameters": AnyCodable(tool.parameters.mapValues(\.jsonValue))]
    }
    return [[
        "type": AnyCodable("custom"), "customType": AnyCodable("pi.share"),
        "id": AnyCodable(String(UUID().uuidString.prefix(8)).lowercased()),
        "parentId": AnyCodable(parentId ?? NSNull() as Any),
        "timestamp": AnyCodable(timestamp),
        "data": AnyCodable(["systemPrompt": session.agent.state.systemPrompt,
                             "tools": tools.map { $0.mapValues(\.jsonValue) }] as [String: Any])
    ]]
}

@MainActor
func shareSession(
    session: AgentSession,
    tui: TUI,
    editorContainer: Container,
    editor: EditorComponentView,
    showStatus: @escaping (String) -> Void,
    showError: @escaping (String) -> Void,
    dependencies: SessionShareDependencies = SessionShareDependencies()
) async {
    let jsonlData: Data
    do {
        let jsonl = try serializeSessionBranch(session.sessionManager) { parentId, timestamp in
            createShareTrailingEntries(session: session, parentId: parentId, timestamp: timestamp)
        }
        jsonlData = Data(jsonl.utf8)
    } catch {
        showError("Failed to export session: \(error.localizedDescription)")
        return
    }

    do {
        try await PiSwiftCodingAgent.shareSession(
            settingsManager: session.settingsManager,
            resolveRadiusToken: { await dependencies.resolveRadiusToken(session) },
            uploadRadius: { token in
                await shareSessionViaRadius(
                    jsonlData: jsonlData,
                    token: token,
                    tui: tui,
                    editorContainer: editorContainer,
                    editor: editor,
                    showStatus: showStatus,
                    showError: showError,
                    dependencies: dependencies
                )
            },
            uploadGist: {
                await shareSessionAsGist(
                    session: session,
                    tui: tui,
                    editorContainer: editorContainer,
                    editor: editor,
                    showStatus: showStatus,
                    showError: showError,
                    dependencies: dependencies
                )
            }
        )
    } catch {
        showError(error.localizedDescription)
    }
}

@MainActor
private func shareSessionViaRadius(
    jsonlData: Data,
    token: String,
    tui: TUI,
    editorContainer: Container,
    editor: EditorComponentView,
    showStatus: @escaping (String) -> Void,
    showError: @escaping (String) -> Void,
    dependencies: SessionShareDependencies
) async {
    let loader = BorderedLoader(tui: tui, theme: theme, message: "Uploading to Radius...")
    editorContainer.clear()
    editorContainer.addChild(loader)
    tui.setFocus(loader)
    tui.requestRender()
    var restored = false
    let restoreEditor = {
        guard !restored else { return }
        restored = true
        loader.dispose()
        editorContainer.clear()
        editorContainer.addChild(editor)
        tui.setFocus(editor)
        tui.requestRender()
    }
    let cancelToken = CancellationToken()
    loader.signal.onCancel { cancelToken.cancel() }
    loader.onAbort = {
        restoreEditor()
        showStatus("Share cancelled")
    }
    defer { restoreEditor() }

    do {
        let shareURL = try await dependencies.uploadRadius(jsonlData, token, cancelToken)
        guard !loader.signal.isCancelled else { return }
        restoreEditor()
        showStatus("Share URL: \(hyperlink(shareURL, url: shareURL))")
    } catch {
        if !loader.signal.isCancelled {
            restoreEditor()
            if let shareError = error as? SessionShareError {
                showError(shareError.localizedDescription)
            } else {
                showError("Failed to upload Radius artifact: \(error.localizedDescription)")
            }
        }
    }
}

@MainActor
private func shareSessionAsGist(
    session: AgentSession,
    tui: TUI,
    editorContainer: Container,
    editor: EditorComponentView,
    showStatus: @escaping (String) -> Void,
    showError: @escaping (String) -> Void,
    dependencies: SessionShareDependencies
) async {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pi-share-" + UUID().uuidString)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    } catch {
        showError("Failed to export session: \(error.localizedDescription)")
        return
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    let token = CancellationToken()
    do {
        let auth = try await dependencies.runGH(["auth", "status"], token)
        guard auth.code == 0 else {
            showError(auth.code == 127
                ? "GitHub CLI (gh) is not installed. Install it from https://cli.github.com/"
                : "GitHub CLI is not logged in. Run 'gh auth login' first.")
            return
        }
    } catch {
        showError("GitHub CLI (gh) is not installed. Install it from https://cli.github.com/")
        return
    }
    let path = directory.appendingPathComponent("session.html").path
    do {
        try await dependencies.exportHTML(session, path, theme.name)
    } catch {
        showError("Failed to export session: \(error.localizedDescription)")
        return
    }

    let loader = BorderedLoader(tui: tui, theme: theme, message: "Creating gist...")
    editorContainer.clear()
    editorContainer.addChild(loader)
    tui.setFocus(loader)
    tui.requestRender()
    var restored = false
    let restoreEditor = {
        guard !restored else { return }
        restored = true
        loader.dispose()
        editorContainer.clear()
        editorContainer.addChild(editor)
        tui.setFocus(editor)
        tui.requestRender()
    }
    loader.signal.onCancel { token.cancel() }
    loader.onAbort = {
        restoreEditor()
        showStatus("Share cancelled")
    }
    defer { restoreEditor() }
    do {
        let result = try await dependencies.runGH(["gist", "create", "--public=false", path], token)
        guard !loader.signal.isCancelled else { return }
        restoreEditor()
        guard result.code == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            showError("Failed to create gist: \(detail.isEmpty ? "Unknown error" : detail)")
            return
        }
        let gistURL = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let gistID = gistURL.components(separatedBy: "/").last, !gistID.isEmpty else {
            showError("Failed to parse gist ID from gh output")
            return
        }
        let base = ProcessInfo.processInfo.environment["PI_SHARE_VIEWER_URL"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://pi.dev/session/"
        let previewURL = base + "#" + gistID
        showStatus("Share URL: \(hyperlink(previewURL, url: previewURL))\nGist: \(hyperlink(gistURL, url: gistURL))")
    } catch {
        if !loader.signal.isCancelled {
            showError("Failed to create gist: \(error.localizedDescription)")
        }
    }
}
