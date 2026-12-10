import ArgumentParser
import Darwin
import Foundation
import PiSwiftAI
import PiSwiftCodingAgent

struct SessionSubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "session",
        shouldDisplay: false
    )

    @OptionGroup var cli: CLIOptions

    mutating func run() async throws {
        try await PiCodingAgentCLI.runSession(cli)
    }
}

struct PackageSubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "package",
        abstract: "Manage packages",
        helpNames: []
    )

    @OptionGroup var cli: CLIOptions

    @Flag(name: [.customShort("h"), .customLong("help")])
    var packageHelp = false

    mutating func run() async throws {
        markCodingAgentEnvironment()
        time("start")
        let arguments = cli.rawMessages + (packageHelp ? ["--help"] : [])
        let handled = await handlePackageCommand(
            arguments,
            approve: cli.approve,
            noApprove: cli.noApprove,
            noExtensions: cli.noExtensions,
            offline: cli.offline || CLIOptions.isOfflineEnvironmentEnabled()
        )
        if !handled {
            fputs("Unknown package command.\n", stderr)
            Darwin.exit(1)
        }
        if let exitCode = consumePackageCommandExitCode() {
            Darwin.exit(exitCode)
        }
    }
}

struct ConfigSubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Configure resources"
    )

    @OptionGroup var cli: CLIOptions

    mutating func run() async throws {
        markCodingAgentEnvironment()
        time("start")
        try await runConfigSubcommand(cli)
    }
}

private func runConfigSubcommand(_ cli: CLIOptions) async throws {
    let cwd = FileManager.default.currentDirectoryPath
    let agentDir = getAgentDir()
    let startupSettingsManager = SettingsManager.create(cwd, agentDir, projectTrusted: false)
    await runFirstTimeSetupIfNeeded(
        settingsManager: startupSettingsManager,
        isInteractive: true
    )
    let authStorage = makeHostAuthStorage()
    let clientIdentityPolicy = CLIClientIdentityPolicy(startupSettingsManager)
    let modelRegistry = ModelRegistry(authStorage, agentDir, clientIdentityProvider: {
        clientIdentityPolicy.identity()
    })
    let trustChoice = projectTrustChoice(approve: cli.approve, noApprove: cli.noApprove)
    let trustContext = await resolveProjectTrustForCLI(
        cwd: cwd,
        agentDir: agentDir,
        modelRegistry: modelRegistry,
        eventBus: createEventBus(),
        choice: trustChoice,
        persistChoice: trustChoice != nil,
        noExtensions: cli.noExtensions,
        mode: .tui,
        hasUI: true
    )
    let settingsManager = trustContext.settingsManager
    clientIdentityPolicy.useSettings(settingsManager)
    reportSubcommandSettingsErrors(settingsManager, context: "config command")
    let packageManager = DefaultPackageManager(
        cwd: cwd,
        agentDir: agentDir,
        settingsManager: settingsManager,
        projectTrusted: trustContext.trust.trusted,
        offline: cli.offline || CLIOptions.isOfflineEnvironmentEnabled(),
        builtinExtensions: builtInExtensions.map(\.name)
    )
    let resolvedPaths = try await packageManager.resolve()
    await selectConfig(
        resolvedPaths: resolvedPaths,
        settingsManager: settingsManager,
        cwd: cwd,
        agentDir: agentDir,
        initialProjectMode: cli.configLocal,
        projectTrusted: trustContext.trust.trusted
    )
}

private func reportSubcommandSettingsErrors(_ settingsManager: SettingsManager, context: String) {
    reportStartupDiagnostics(collectSettingsDiagnostics(settingsManager))
}

struct AuthSubcommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Log in to and out of model providers, or check and export credentials",
        discussion: """
        Usage:
          pi auth login <provider> [--api-key] [--no-browser]
          pi auth logout <provider>
          pi auth print-api-key [--provider <provider>] [--model <model>]
          pi auth print-bearer-token [--provider <provider>] [--model <model>] [--min-expiry <duration>]
          pi auth check [--provider <provider>] [--model <model>] [--json] [--credentials] [--no-refresh]

        Log in to and out of model providers, print their credentials for external clients, or check that they are ready.
        Credentials are stored in ~/.pi/agent/auth.json.

        Commands:
          login <provider>        Sign in with an account in the browser, or save an API key, then exit
          logout <provider>       Remove the stored credentials; environment variables and models.json stay
          print-api-key           Print the resolved API key
          print-bearer-token      Print a resolved OAuth bearer token (refreshes if expired)
          check                   Print ready, not_ready, or invalid; exit with 0, 1, or 2

        Options for print-api-key, print-bearer-token, and check (at least one is required):
          --provider <provider>   Resolve credentials for a provider
          --model <model>         Resolve credentials from a model

        Options for login:
          --api-key               Save an API key instead of signing in with an account
          --no-browser            Do not open a browser; use another sign-in method, e.g. device code

        Other options:
          --min-expiry <duration> Minimum remaining token lifetime for print-bearer-token, e.g. 30m or 1h
          --json                  Print the check result as JSON
          --credentials           Emit the credential from check, or include it in JSON output
          --no-refresh            Do not refresh expired OAuth credentials during check
        """,
        subcommands: [
            AuthLoginSubcommand.self,
            AuthLogoutSubcommand.self,
            AuthCheckSubcommand.self,
            PrintAPIKeySubcommand.self,
            PrintBearerTokenSubcommand.self,
        ]
    )

    @Option(help: "Provider name")
    var provider: String?

    @Option(help: "Model ID")
    var model: String?
}

struct AuthCheckSubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check",
        abstract: "Check provider authentication",
        usage: "\(APP_NAME) auth check (--provider <provider> | --model <model>) [--credentials]"
    )

    @ParentCommand var parent: AuthSubcommand

    @Flag(
        name: [.customLong("credentials"), .customLong("show-credential")],
        help: "Include the resolved credential in output"
    )
    var showCredential = false

    mutating func run() async throws {
        markCodingAgentEnvironment()
        let context = makeAuthCommandContext(provider: parent.provider, model: parent.model)
        let result = await runAuthCheck(
            provider: context.provider,
            model: context.model,
            showCredential: showCredential,
            registry: context.registry,
            authStorage: context.authStorage
        )
        finishSubcommand(result)
    }
}

struct PrintAPIKeySubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "print-api-key",
        abstract: "Print an API key",
        usage: "\(APP_NAME) auth print-api-key (--provider <provider> | --model <model>)"
    )

    @ParentCommand var parent: AuthSubcommand

    mutating func run() async throws {
        markCodingAgentEnvironment()
        let context = makeAuthCommandContext(provider: parent.provider, model: parent.model)
        let result = await runCredentialPrint(
            kind: .apiKey,
            provider: context.provider,
            model: context.model,
            registry: context.registry,
            authStorage: context.authStorage
        )
        finishSubcommand(result)
    }
}

struct PrintBearerTokenSubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "print-bearer-token",
        abstract: "Print an OAuth bearer token",
        usage: "\(APP_NAME) auth print-bearer-token (--provider <provider> | --model <model>) [--min-expiry <duration>]"
    )

    @ParentCommand var parent: AuthSubcommand

    @Option(
        name: [.customLong("min-expiry"), .customLong("minimum-validity-ms")],
        help: "Required token validity, for example 300000ms, 30m, or 1h"
    )
    var minimumValidity: OAuthValidityDuration?

    mutating func run() async throws {
        markCodingAgentEnvironment()
        let context = makeAuthCommandContext(provider: parent.provider, model: parent.model)
        let result = await runCredentialPrint(
            kind: .bearerToken,
            provider: context.provider,
            model: context.model,
            minimumOAuthValidityMs: minimumValidity?.milliseconds ?? defaultBearerTokenValidityMs,
            registry: context.registry,
            authStorage: context.authStorage
        )
        finishSubcommand(result)
    }
}

struct UpdateSubcommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Update Pi resources"
    )

    @Flag(help: "Refresh model catalogs")
    var models = false

    mutating func run() async throws {
        markCodingAgentEnvironment()
        guard models else {
            finishSubcommand(CLICommandResult.failure("Specify --models to refresh model catalogs."))
            return
        }

        let agentDir = getAgentDir()
        let authStorage = makeHostAuthStorage()
        // ModelRegistry does not perform a network refresh during initialization.
        // Its networkEnabled=false setting also disables explicit refresh calls, so
        // this command enables only the forced refresh that follows.
        let registry = ModelRegistry(authStorage, agentDir)
        let result = await runModelsUpdate { options in
            await registry.refresh(options)
        }
        finishSubcommand(result)
    }
}

struct CLICommandResult: Sendable {
    var stdout: String?
    var stderr: String?
    var exitCode: Int32

    static func success(_ stdout: String) -> CLICommandResult {
        CLICommandResult(stdout: stdout, stderr: nil, exitCode: 0)
    }

    static func failure(_ stderr: String) -> CLICommandResult {
        CLICommandResult(stdout: nil, stderr: stderr, exitCode: 1)
    }
}

private let defaultBearerTokenValidityMs = 30 * 60 * 1_000.0

enum CredentialPrintKind: Sendable {
    case apiKey
    case bearerToken
}

struct OAuthValidityDuration: ExpressibleByArgument, Sendable {
    var milliseconds: Double

    init(milliseconds: Double) {
        self.milliseconds = milliseconds
    }

    init?(argument: String) {
        let pattern = #"^(\d+)(ms|s|m|h)?$"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: argument,
                range: NSRange(argument.startIndex..., in: argument)
              ),
              let amountRange = Range(match.range(at: 1), in: argument),
              let amount = Double(argument[amountRange]) else {
            return nil
        }

        let unit: String
        if let unitRange = Range(match.range(at: 2), in: argument) {
            unit = String(argument[unitRange])
        } else {
            unit = "ms"
        }
        let multiplier: Double
        switch unit {
        case "ms": multiplier = 1
        case "s": multiplier = 1_000
        case "m": multiplier = 60_000
        case "h": multiplier = 3_600_000
        default: return nil
        }
        milliseconds = amount * multiplier
    }
}

private struct AuthCommandContext {
    var provider: String?
    var model: String?
    var registry: ModelRegistry
    var authStorage: AuthStorage
}

private func makeAuthCommandContext(provider: String?, model: String?) -> AuthCommandContext {
    let agentDir = getAgentDir()
    let authStorage = makeHostAuthStorage()
    let registry = ModelRegistry(
        authStorage,
        agentDir,
        modelsStore: InMemoryModelsStore(),
        networkEnabled: false
    )
    return AuthCommandContext(
        provider: provider,
        model: model,
        registry: registry,
        authStorage: authStorage
    )
}

private func finishSubcommand(_ result: CLICommandResult) {
    if let output = result.stdout {
        fputs("\(output)\n", stdout)
    }
    if let diagnostic = result.stderr {
        fputs("Error: \(diagnostic)\n", stderr)
    }
    if result.exitCode != 0 {
        Darwin.exit(result.exitCode)
    }
}

func runAuthCheck(
    provider cliProvider: String?,
    model cliModel: String?,
    showCredential: Bool,
    registry: ModelRegistry,
    authStorage: AuthStorage
) async -> CLICommandResult {
    await registry.resolveUnknownStoredProviderAuth()
    switch resolveAuthProvider(provider: cliProvider, model: cliModel, registry: registry) {
    case .failure(let message):
        return .failure(message)
    case .success(let provider, let model):
        guard knownProvider(provider, registry: registry) else {
            return .failure("Unknown provider \"\(provider)\". Use --list-models to see available providers.")
        }
        guard let source = credentialSource(provider: provider, authStorage: authStorage) else {
            return .failure("Authentication is not configured for \(provider).")
        }
        let value: String?
        if provider == KnownProvider.googleAIUltra.rawValue, let model {
            value = await registry.credential(for: model, type: source.authType == .oauth ? .oauth : .apiKey,
                                              minimumOAuthValidityMs: defaultOAuthMinimumValidityMs)
        } else {
            value = await authStorage.getApiKey(provider, minimumOAuthValidityMs: defaultOAuthMinimumValidityMs)
        }
        guard let credential = value, !credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure("Authentication for \(provider) is configured but is not usable.")
        }
        if case .oauth(let oauth) = authStorage.get(provider),
           !oauthMeetsMinimumValidity(oauth, minimumValidityMs: defaultOAuthMinimumValidityMs) {
            return .failure("OAuth credential for \(provider) could not meet the minimum validity requirement.")
        }

        let type = source.authType == .oauth ? "OAuth" : "API key"
        var output = "Authentication for \(provider) is usable (\(type), \(source.description))."
        if showCredential {
            output += "\n\(credential)"
        }
        return .success(output)
    }
}

func runCredentialPrint(
    kind: CredentialPrintKind,
    provider cliProvider: String?,
    model cliModel: String?,
    minimumOAuthValidityMs: Double = defaultBearerTokenValidityMs,
    registry: ModelRegistry,
    authStorage: AuthStorage
) async -> CLICommandResult {
    let models: [Model]
    if let provider = cliProvider?.trimmingCharacters(in: .whitespacesAndNewlines), !provider.isEmpty {
        guard knownProvider(provider, registry: registry) else {
            return .failure("Unknown provider \"\(provider)\". Use --list-models to see available providers.")
        }
        switch resolveAuthProvider(provider: provider, model: cliModel, registry: registry) {
        case .failure(let message):
            return .failure(message)
        case .success(let provider, let model):
            if let error = credentialTypeError(kind: kind, provider: provider, authStorage: authStorage) {
                return .failure(error)
            }
            guard let model else {
                return await credentialPrintForProvider(kind: kind, provider: provider,
                    minimumOAuthValidityMs: minimumOAuthValidityMs, authStorage: authStorage)
            }
            models = [model]
        }
    } else {
        guard let model = cliModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
            return .failure("Specify --provider <provider> or --model <model>.")
        }
        models = registry.credentialModels(matching: model)
        guard !models.isEmpty else {
            return .failure("Model \"\(model)\" not found. Use --list-models to see available models.")
        }
    }

    var credentials: [(provider: String, value: String)] = []
    for model in models {
        if let value = await registry.credential(for: model, type: kind == .apiKey ? .apiKey : .oauth,
            minimumOAuthValidityMs: kind == .bearerToken ? minimumOAuthValidityMs : nil),
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            credentials.append((model.provider, value))
        }
    }
    if credentials.count == 1 {
        return .success(credentials[0].value)
    }
    if credentials.isEmpty {
        let type = kind == .apiKey ? "API key" : "OAuth bearer token"
        return .failure("No usable \(type) is configured")
    }
    let providers = credentials.map(\.provider).joined(separator: ", ")
    return .failure("Multiple configured providers matched (\(providers)). Specify --provider.")
}

private func credentialPrintForProvider(
    kind: CredentialPrintKind,
    provider: String,
    minimumOAuthValidityMs: Double,
    authStorage: AuthStorage
) async -> CLICommandResult {
    switch kind {
    case .apiKey:
        guard let credential = await authStorage.getApiKey(provider),
              !credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure("No usable API key is configured for \(provider).")
        }
        return .success(credential)

    case .bearerToken:
        let requiredValidity = max(defaultOAuthMinimumValidityMs, minimumOAuthValidityMs)
        guard await authStorage.getApiKey(
            provider,
            minimumOAuthValidityMs: requiredValidity
        ) != nil,
        case .oauth(let refreshed) = authStorage.get(provider),
        oauthMeetsMinimumValidity(refreshed, minimumValidityMs: requiredValidity),
        !refreshed.access.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(
                "OAuth credential for \(provider) could not be refreshed to meet the minimum validity requirement."
            )
        }
        return .success(refreshed.access)
    }
}

private func credentialTypeError(kind: CredentialPrintKind, provider: String, authStorage: AuthStorage) -> String? {
    if case .oauth? = authStorage.get(provider) {
        return kind == .apiKey ? "Provider \"\(provider)\" is configured with OAuth, not an API key" : nil
    }
    return kind == .bearerToken ? "Provider \"\(provider)\" is not configured with an OAuth bearer token" : nil
}

func runModelsUpdate(
    timeoutNanoseconds: UInt64 = 15_000_000_000,
    refresh: @escaping @Sendable (ModelsRefreshOptions) async -> ModelsRefreshResult
) async -> CLICommandResult {
    let signal = CancellationToken()
    let timeout = Task {
        do {
            try await Task.sleep(nanoseconds: timeoutNanoseconds)
            signal.cancel()
        } catch {
            // The refresh completed before the timeout.
        }
    }
    defer { timeout.cancel() }

    let result = await refresh(ModelsRefreshOptions(
        allowNetwork: true,
        providers: nil,
        force: true,
        signal: signal
    ))
    if result.aborted {
        return .failure("Model catalog refresh timed out.")
    }
    let warnings = result.catalogWarnings(commandName: APP_NAME)
    let failures = result.catalogFailures
    if !failures.isEmpty {
        let details = failures
            .map { provider, error in "\(provider): \(error.localizedDescription)" }
            .sorted()
            .joined(separator: "; ")
        return .failure((warnings + ["Could not refresh model catalogs: \(details)"]).joined(separator: "\n"))
    }
    return CLICommandResult(stdout: "Model catalogs refreshed",
                            stderr: warnings.isEmpty ? nil : warnings.joined(separator: "\n"), exitCode: 0)
}

private enum AuthProviderResolution {
    case success(String, Model?)
    case failure(String)
}

private func resolveAuthProvider(
    provider cliProvider: String?,
    model cliModel: String?,
    registry: ModelRegistry
) -> AuthProviderResolution {
    let provider = cliProvider?.trimmingCharacters(in: .whitespacesAndNewlines)
    let model = cliModel?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard provider?.isEmpty == false || model?.isEmpty == false else {
        return .failure("Specify --provider <provider> or --model <model>.")
    }
    guard let model, !model.isEmpty else {
        let requested = provider ?? ""
        let ultra = KnownProvider.googleAIUltra.rawValue
        if requested.caseInsensitiveCompare(ultra) == .orderedSame, registry.authStorage.googleAIUltraClient != nil,
           let id = defaultModelId(forProvider: ultra) {
            let model = registry.find(ultra, id) ?? PiSwiftAI.getModel(provider: ultra, modelId: id)
            return .success(ultra, model)
        }
        let canonical = registry.getAll().first {
            $0.provider.caseInsensitiveCompare(requested) == .orderedSame
        }?.provider
        return .success(canonical ?? requested, nil)
    }

    let resolved = resolveCliModel(
        cliProvider: provider,
        cliModel: model,
        cliThinking: nil,
        inlineApiKey: false,
        modelRegistry: registry
    )
    if let error = resolved.error {
        return .failure(error)
    }
    guard let resolvedModel = resolved.model else {
        return .failure("Unable to resolve model \"\(model)\".")
    }
    return .success(resolvedModel.provider, resolvedModel)
}

private func knownProvider(_ provider: String, registry: ModelRegistry) -> Bool {
    if provider.caseInsensitiveCompare(KnownProvider.googleAIUltra.rawValue) == .orderedSame,
       registry.authStorage.googleAIUltraClient != nil { return true }
    return registry.getAll().contains { $0.provider.caseInsensitiveCompare(provider) == .orderedSame }
}

private enum AuthType {
    case apiKey
    case oauth
}

private struct CredentialSource {
    var authType: AuthType
    var description: String
}

private func credentialSource(provider: String, authStorage: AuthStorage) -> CredentialSource? {
    switch authStorage.get(provider) {
    case .apiKey?:
        return CredentialSource(authType: .apiKey, description: "auth.json")
    case .oauth?:
        return CredentialSource(authType: .oauth, description: "OAuth in auth.json")
    case nil:
        if let names = findEnvKeys(provider: provider) {
            return CredentialSource(
                authType: .apiKey,
                description: "environment variable \(names.joined(separator: ", "))"
            )
        }
        return nil
    }
}

private func oauthMeetsMinimumValidity(
    _ credential: OAuthCredential,
    minimumValidityMs: Double,
    now: Double = Date().timeIntervalSince1970 * 1_000
) -> Bool {
    guard let expires = credential.expires else { return false }
    return now + max(defaultOAuthMinimumValidityMs, minimumValidityMs) < expires
}
