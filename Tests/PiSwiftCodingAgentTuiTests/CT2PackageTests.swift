import Foundation
import MiniTui
import PiSwiftAgent
@testable import PiSwiftCodingAgent
import Testing
@testable import PiSwiftCodingAgentTui

@MainActor @Suite struct CT2PackageTests {
    @Test func updateNoticeListsEveryPackageInResultOrder() async throws {
        let session = t3aSession()
        defer { session.dispose() }
        let mode = InteractiveMode(session: session, version: "test", offline: false)
        let check = try #require(mode.startPackageUpdateCheck { _ in ["pi-tools", "example/project"] })
        await check.value
        let lines = toolTestText(mode.chatContainer).components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let title = try #require(lines.firstIndex(of: "Package Updates Available"))
        #expect(Array(lines.dropFirst(title + 1).prefix(4)) == [
            "Package updates are available. Run pi-coding-agent package update",
            "Packages:", "- pi-tools", "- example/project",
        ])
    }

    @Test func emptyFailedAndOfflineChecksAreSilent() async throws {
        let session = t3aSession()
        defer { session.dispose() }
        let mode = InteractiveMode(session: session, version: "test", offline: false)
        let empty = try #require(mode.startPackageUpdateCheck { _ in [] })
        await empty.value
        struct Unavailable: Error {}
        let failed = try #require(mode.startPackageUpdateCheck { _ in throw Unavailable() })
        await failed.value
        #expect(mode.chatContainer.children.isEmpty)

        let offline = InteractiveMode(session: session, version: "test", offline: true)
        let task = offline.startPackageUpdateCheck { _ in
            Issue.record("Offline mode ran the package check")
            return ["unexpected"]
        }
        #expect(task == nil)
        #expect(offline.chatContainer.children.isEmpty)
    }

    @Test(arguments: [true, false]) func checkUsesSessionProjectTrust(trusted: Bool) async throws {
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cwd) }
        let installed = cwd.appendingPathComponent(".pi/npm/node_modules/pi-tools")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try Data(#"{"name":"pi-tools","version":"1.0.0"}"#.utf8).write(to: installed.appendingPathComponent("package.json"))
        let settings = SettingsManager.inMemory()
        settings.setProjectPackages([.simple("npm:pi-tools")])
        let session = AgentSession(config: AgentSessionConfig(
            agent: Agent(AgentOptions(initialState: AgentState(systemPrompt: "", model: t3aModel(), thinkingLevel: .off))),
            sessionManager: .inMemory(cwd.path), settingsManager: settings,
            resourceLoader: DefaultResourceLoader(DefaultResourceLoaderOptions(cwd: cwd.path, settingsManager: settings)),
            projectTrusted: trusted, modelRegistry: loginTestRegistry()))
        defer { session.dispose() }
        let mode = InteractiveMode(session: session, version: "test", offline: false)
        let check = try #require(mode.startPackageUpdateCheck { manager in
            manager.setCommandRunnerForTests { _, args, _ in
                #expect(trusted)
                #expect(args.suffix(4) == ["view", "pi-tools", "version", "--json"])
                return ExecResult(stdout: "2.0.0", stderr: "", code: 0, killed: false)
            }
            return await manager.checkForAvailableUpdates().map(\.displayName)
        })
        await check.value
        #expect(toolTestText(mode.chatContainer).contains("- pi-tools") == trusted)
    }

    private func selector(_ settings: SettingsManager, source: String, userEnabled: Bool,
                          cwd: String = "/tmp/project", agentDir: String = "/tmp/agent",
                          projectMode: Bool = true) -> ConfigSelectorComponent {
        let resource = ResolvedResource(path: "/tmp/package/skills/example/SKILL.md", enabled: userEnabled,
            metadata: PathMetadata(source: source, scope: "user", origin: "package", baseDir: "/tmp/package"))
        let paths = ResolvedPaths(skills: [resource])
        return ConfigSelectorComponent(resolvedPaths: paths, settingsManager: settings,
            cwd: cwd, agentDir: agentDir, onClose: {}, onExit: {}, requestRender: {},
            initialProjectMode: projectMode, globalResolvedPaths: paths)
    }

    @Test func projectPackageOverrideRoundTripsAndLastPatternRemovesDelta() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cwd = root.appendingPathComponent("project").path
        let agentDir = root.appendingPathComponent("agent").path
        let settings = SettingsManager.create(cwd, agentDir)
        let source = "../shared-package"
        let projectSource = "../../shared-package"
        settings.setPackages([.simple(source)])
        let editor = selector(settings, source: source, userEnabled: true, cwd: cwd, agentDir: agentDir)
        #expect(toolTestText(editor).contains("inherited global"))
        editor.handleInput(" ")
        #expect(toolTestText(editor).contains("project unload"))
        await settings.flush()
        let restored = SettingsManager.create(cwd, agentDir)
        #expect(restored.getProjectSettings().packages == [
            .filtered(PackageFilterSource(source: projectSource, autoload: false, skills: ["-skills/example/SKILL.md"]))
        ])
        #expect(restored.getGlobalSettings().packages == [.simple(source)])
        let reopened = selector(restored, source: source, userEnabled: true, cwd: cwd, agentDir: agentDir)
        reopened.handleInput(" ")
        #expect(toolTestText(reopened).contains("project load"))
        reopened.handleInput(" ")
        await restored.flush()
        #expect(SettingsManager.create(cwd, agentDir).getProjectSettings().packages == [])
    }

    @Test func editsRetainOtherFieldsAndExplicitAutoload() {
        let source = "npm:pi-tools@1.2.3"
        for flag in [true, false] {
            let settings = SettingsManager.inMemory()
            settings.setPackages([.filtered(PackageFilterSource(source: source, autoload: flag, themes: []))])
            let editor = selector(settings, source: source, userEnabled: true, projectMode: false)
            editor.handleInput(" ")
            #expect(settings.getGlobalSettings().packages == [
                .filtered(PackageFilterSource(source: source, autoload: flag,
                    skills: ["-skills/example/SKILL.md"], themes: []))
            ])
            settings.setProjectPackages([.filtered(PackageFilterSource(source: source, autoload: flag, prompts: ["+keep"]))])
            editor.handleInput("\t")
            editor.handleInput(" ")
            #expect(settings.getProjectSettings().packages == [
                .filtered(PackageFilterSource(source: source, autoload: flag, skills: ["+skills/example/SKILL.md"],
                    prompts: ["+keep"]))
            ])
        }
    }

    @Test func emptyListsHaveScopeSpecificInheritance() {
        let source = "git:example.test/pi-tools"
        for flag: Bool? in [false, true, nil] {
            let settings = SettingsManager.inMemory()
            settings.setProjectPackages([.filtered(PackageFilterSource(source: source, autoload: flag, skills: []))])
            let editor = selector(settings, source: source, userEnabled: false)
            if flag == false {
                #expect(toolTestText(editor).contains("inherited global"))
                editor.handleInput(" ")
                #expect(toolTestText(editor).contains("project load"))
            } else {
                #expect(toolTestText(editor).contains("project unload"))
                editor.handleInput(" ")
                #expect(settings.getProjectSettings().packages == [.simple(source)])
            }
        }
        #expect(updatePackageSources(packages: [], source: source, resourceType: .skills,
            pattern: "skills/example/SKILL.md", enabled: nil, createProjectDelta: true).isEmpty)
    }
}
