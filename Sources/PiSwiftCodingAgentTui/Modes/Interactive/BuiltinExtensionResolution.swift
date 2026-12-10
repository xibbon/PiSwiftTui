import PiSwiftCodingAgent

/// Resolve built-in flags with PiSwift. Package resources need no second resolution.
public func resolveBuiltinExtensionPaths(settingsManager: SettingsManager, names: [String], cwd: String, agentDir: String, projectTrusted: Bool = true) async throws -> ResolvedPaths {
    var global = Settings()
    global.extensions = settingsManager.getGlobalSettings().extensions
    let settings = SettingsManager.inMemory(global)
    if projectTrusted { settings.setProjectExtensionPaths(settingsManager.getProjectSettings().extensions ?? []) }
    return try await DefaultPackageManager(cwd: cwd, agentDir: agentDir, settingsManager: settings,
        projectTrusted: projectTrusted, offline: true, builtinExtensions: names).resolve()
}

/// Read the user settings and installed packages to get the inherited state for the config editor.
public func resolveGlobalConfigPaths(settingsManager: SettingsManager, names: [String], cwd: String,
                                     agentDir: String) async throws -> ResolvedPaths {
    try await DefaultPackageManager(cwd: cwd, agentDir: agentDir, settingsManager: settingsManager,
        projectTrusted: false, offline: true, builtinExtensions: names).resolve()
}
