import Foundation
import MiniTui
import PiSwiftCodingAgent

enum ResourceType: String {
    case extensions
    case skills
    case prompts
    case themes

    var patterns: WritableKeyPath<PackageFilterSource, [String]?> {
        switch self {
        case .extensions: \.extensions
        case .skills: \.skills
        case .prompts: \.prompts
        case .themes: \.themes
        }
    }

    var label: String {
        switch self {
        case .extensions:
            return "Extensions"
        case .skills:
            return "Skills"
        case .prompts:
            return "Prompts"
        case .themes:
            return "Themes"
        }
    }
}

private func stripPatternPrefix(_ pattern: String) -> String {
    if pattern.hasPrefix("!") || pattern.hasPrefix("+") || pattern.hasPrefix("-") {
        return String(pattern.dropFirst())
    }
    return pattern
}

/// Compatibility for old clients. Production flags come from DefaultPackageManager.resolve().
public func builtinExtensionSetting(path: String, global: [String], project: [String])
    -> (enabled: Bool, projectOverride: Bool) {
    let globalEnabled = !global.contains("-" + path)
        && (!global.contains("!" + path) || global.contains("+" + path))
    guard let entry = project.last(where: { stripPatternPrefix($0) == path
        && ($0.hasPrefix("+") || $0.hasPrefix("-") || $0.hasPrefix("!")) }) else {
        return (globalEnabled, false)
    }
    return (entry.hasPrefix("+"), true)
}

func updateResourcePatterns(current: [String], pattern: String, enabled: Bool) -> [String] {
    let updated = current.filter { stripPatternPrefix($0) != pattern }
    let entry = (enabled ? "+" : "-") + pattern
    return updated + [entry]
}

func updatePackageSources(
    packages: [PackageSource],
    source: String,
    resourceType: ResourceType,
    pattern: String,
    enabled: Bool?,
    createProjectDelta: Bool = false
) -> [PackageSource] {
    var result = packages
    let index: Int
    var filter: PackageFilterSource
    if let existing = packages.firstIndex(where: { $0.source == source }) {
        index = existing
        switch packages[index] {
        case .simple: filter = PackageFilterSource(source: source)
        case .filtered(let value): filter = value
        }
    } else {
        guard createProjectDelta, enabled != nil else { return packages }
        index = result.endIndex
        filter = PackageFilterSource(source: source, autoload: false)
        result.append(.filtered(filter))
    }

    var patterns = (filter[keyPath: resourceType.patterns] ?? []).filter { stripPatternPrefix($0) != pattern }
    if let enabled {
        patterns.append((enabled ? "+" : "-") + pattern)
    }
    filter[keyPath: resourceType.patterns] = patterns.isEmpty ? nil : patterns

    if filter.extensions != nil || filter.skills != nil || filter.prompts != nil || filter.themes != nil {
        result[index] = .filtered(filter)
    } else if filter.autoload == false {
        result.remove(at: index)
    } else {
        result[index] = .simple(source)
    }
    return result
}

private final class ResourceItem {
    let id: String
    let path: String
    var enabled: Bool
    let metadata: PathMetadata
    let resourceType: ResourceType
    let displayName: String
    let groupKey: String
    let subgroupKey: String

    init(
        path: String,
        enabled: Bool,
        metadata: PathMetadata,
        resourceType: ResourceType,
        displayName: String,
        groupKey: String,
        subgroupKey: String
    ) {
        self.path = path
        self.enabled = enabled
        self.metadata = metadata
        self.resourceType = resourceType
        self.displayName = displayName
        self.groupKey = groupKey
        self.subgroupKey = subgroupKey
        self.id = "\(resourceType.rawValue)|\(path)"
    }
}

private final class ResourceSubgroup {
    let key: String
    let type: ResourceType
    let label: String
    var items: [ResourceItem]

    init(key: String, type: ResourceType, label: String, items: [ResourceItem] = []) {
        self.key = key
        self.type = type
        self.label = label
        self.items = items
    }
}

private final class ResourceGroup {
    let key: String
    let label: String
    let scope: String
    let origin: String
    let source: String
    var subgroups: [ResourceSubgroup]

    init(
        key: String,
        label: String,
        scope: String,
        origin: String,
        source: String,
        subgroups: [ResourceSubgroup] = []
    ) {
        self.key = key
        self.label = label
        self.scope = scope
        self.origin = origin
        self.source = source
        self.subgroups = subgroups
    }
}

private enum FlatEntry {
    case group(ResourceGroup)
    case subgroup(ResourceSubgroup)
    case item(ResourceItem)

    var isItem: Bool {
        if case .item = self { return true }
        return false
    }
}

private func getGroupLabel(_ metadata: PathMetadata) -> String {
    if metadata.origin == "package" {
        return "\(metadata.source) (\(metadata.scope))"
    }
    if metadata.source == "builtin" { return "Built-in extensions" }
    if metadata.source == "auto" {
        return metadata.scope == "user" ? "User (~/.pi/agent/)" : "Project (.pi/)"
    }
    return metadata.scope == "user" ? "User settings" : "Project settings"
}

private func buildGroups(_ resolved: ResolvedPaths) -> [ResourceGroup] {
    var groupMap: [String: ResourceGroup] = [:]

    func addToGroup(_ resources: [ResolvedResource], resourceType: ResourceType) {
        for resource in resources {
            let metadata = resource.metadata
            let groupKey = "\(metadata.origin):\(metadata.scope):\(metadata.source)"
            let group = groupMap[groupKey] ?? ResourceGroup(
                key: groupKey,
                label: getGroupLabel(metadata),
                scope: metadata.scope,
                origin: metadata.origin,
                source: metadata.source
            )

            let subgroupKey = "\(groupKey):\(resourceType.rawValue)"
            let subgroup = group.subgroups.first { $0.type == resourceType } ?? ResourceSubgroup(
                key: subgroupKey,
                type: resourceType,
                label: resourceType.label
            )

            let fileName = URL(fileURLWithPath: resource.path).lastPathComponent
            let parentFolder = URL(fileURLWithPath: resource.path).deletingLastPathComponent().lastPathComponent
            let displayName: String
            if metadata.source == "builtin" {
                displayName = String(resource.path.dropFirst(BUILTIN_PATH_PREFIX.count))
            } else if resourceType == .extensions, parentFolder != "extensions" {
                displayName = "\(parentFolder)/\(fileName)"
            } else if resourceType == .skills, fileName == "SKILL.md" {
                displayName = parentFolder
            } else {
                displayName = fileName
            }

            let item = ResourceItem(
                path: resource.path,
                enabled: resource.enabled,
                metadata: metadata,
                resourceType: resourceType,
                displayName: displayName,
                groupKey: groupKey,
                subgroupKey: subgroupKey
            )
            subgroup.items.append(item)

            if let index = group.subgroups.firstIndex(where: { $0.type == resourceType }) {
                group.subgroups[index] = subgroup
            } else {
                group.subgroups.append(subgroup)
            }
            groupMap[groupKey] = group
        }
    }

    addToGroup(resolved.extensions, resourceType: .extensions)
    addToGroup(resolved.skills, resourceType: .skills)
    addToGroup(resolved.prompts, resourceType: .prompts)
    addToGroup(resolved.themes, resourceType: .themes)

    var groups = Array(groupMap.values)
    groups.sort { lhs, rhs in
        if lhs.origin != rhs.origin {
            return lhs.origin == "package"
        }
        if lhs.scope != rhs.scope {
            return lhs.scope == "user"
        }
        return lhs.source.localizedCompare(rhs.source) == .orderedAscending
    }

    let typeOrder: [ResourceType: Int] = [
        .extensions: 0,
        .skills: 1,
        .prompts: 2,
        .themes: 3,
    ]

    for group in groups {
        group.subgroups.sort { (typeOrder[$0.type] ?? 0) < (typeOrder[$1.type] ?? 0) }
        for subgroup in group.subgroups {
            subgroup.items.sort { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
        }
    }

    return groups
}

private final class ConfigSelectorHeader: Component {
    var projectMode: Bool

    let projectModeAvailable: Bool

    init(projectMode: Bool, projectModeAvailable: Bool) {
        self.projectMode = projectMode
        self.projectModeAvailable = projectModeAvailable
    }

    func invalidate() {}

    func render(width: Int) -> [String] {
        let title = theme.bold(projectMode ? "Project Local Resources" : "Global Resources")
        let separator = theme.fg(.muted, " · ")
        let switchHint = projectModeAvailable ? keyHint(.tab, "switch mode") + separator : ""
        let hint = switchHint + rawKeyHint("space", projectMode ? "cycle inherit/+/-" : "toggle") + separator
            + keyHint(.selectCancel, "close")
        let spacing = max(1, width - visibleWidth(title) - visibleWidth(hint))
        return [
            truncateToWidth("\(title)\(String(repeating: " ", count: spacing))\(hint)", maxWidth: width, ellipsis: ""),
            theme.fg(.muted, projectMode ? ".pi/settings.json - type to filter" : "Global settings - type to filter"),
        ]
    }
}

private func relativePath(from baseDir: String, to fullPath: String) -> String {
    let base = URL(fileURLWithPath: baseDir).standardized.path
    let target = URL(fileURLWithPath: fullPath).standardized.path
    if target == base { return "" }
    let prefix = base.hasSuffix("/") ? base : "\(base)/"
    if target.hasPrefix(prefix) {
        return String(target.dropFirst(prefix.count))
    }

    let baseComponents = URL(fileURLWithPath: base).standardized.pathComponents
    let targetComponents = URL(fileURLWithPath: target).standardized.pathComponents
    var idx = 0
    let count = min(baseComponents.count, targetComponents.count)
    while idx < count, baseComponents[idx] == targetComponents[idx] {
        idx += 1
    }
    let up = Array(repeating: "..", count: max(0, baseComponents.count - idx))
    let rest = targetComponents[idx...]
    return (up + rest).joined(separator: "/")
}

private final class ResourceList: Component, SystemCursorAware {
    var capturesViewportInput: Bool { true }
    private let groups: [ResourceGroup]
    private let globalGroups: [ResourceGroup]
    private var inheritedPackageEnabled: [String: Bool] = [:]
    private var projectMode: Bool
    private var flatItems: [FlatEntry] = []
    private var filteredItems: [FlatEntry] = []
    private var selectedIndex = 0
    private let searchInput: Input
    private let maxVisible = 15
    private let settingsManager: SettingsManager
    private let cwd: String
    private let agentDir: String
    private var builtinGlobal: [String: Bool]
    private var builtinProject: [String: Bool]
    private var builtinRefreshRevision = 0
    var requestRender: (() -> Void)?

    var onCancel: (() -> Void)?
    var onExit: (() -> Void)?
    var onToggle: ((ResourceItem, Bool) -> Void)?
    var onSwitchScope: (() -> Void)?

    var usesSystemCursor: Bool {
        get { searchInput.usesSystemCursor }
        set { searchInput.usesSystemCursor = newValue }
    }

    init(groups: [ResourceGroup], settingsManager: SettingsManager, cwd: String, agentDir: String, projectMode: Bool, globalPaths: ResolvedPaths) {
        self.groups = groups
        self.globalGroups = buildGroups(globalPaths).filter { $0.scope == "user" || $0.source == "builtin" }
        self.projectMode = projectMode
        self.settingsManager = settingsManager
        self.cwd = cwd
        self.agentDir = agentDir
        self.searchInput = Input()
        let builtins = groups.flatMap { $0.subgroups.flatMap(\.items) }.filter { $0.metadata.source == "builtin" }
        self.builtinProject = Dictionary(uniqueKeysWithValues: builtins.map { ($0.path, $0.enabled) })
        self.builtinGlobal = Dictionary(uniqueKeysWithValues: globalPaths.extensions.filter { $0.metadata.source == "builtin" }.map { ($0.path, $0.enabled) })
        for group in globalGroups where group.origin == "package" {
            for item in group.subgroups.flatMap(\.items) {
                inheritedPackageEnabled[item.id] = item.enabled
            }
        }
        buildFlatList()
        self.filteredItems = flatItems
        selectFirstItem()
    }

    private func buildFlatList() {
        flatItems = []
        for group in projectMode ? groups : globalGroups where group.source == "builtin"
            || group.origin == "package" || group.scope == (projectMode ? "project" : "user") {
            flatItems.append(.group(group))
            for subgroup in group.subgroups {
                flatItems.append(.subgroup(subgroup))
                for item in subgroup.items {
                    if item.metadata.source == "builtin" {
                        item.enabled = (projectMode ? builtinProject : builtinGlobal)[item.path] ?? item.enabled
                    }
                    flatItems.append(.item(item))
                }
            }
        }
        selectFirstItem()
    }

    func setProjectMode(_ projectMode: Bool) {
        self.projectMode = projectMode
        buildFlatList()
        filterItems(searchInput.getValue())
    }

    private func findNextItem(fromIndex: Int, direction: Int) -> Int {
        var idx = fromIndex + direction
        while idx >= 0, idx < filteredItems.count {
            if filteredItems[idx].isItem {
                return idx
            }
            idx += direction
        }
        return fromIndex
    }

    private func filterItems(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            filteredItems = flatItems
            selectFirstItem()
            return
        }

        let lowerQuery = trimmed.lowercased()
        var matchingItemIds = Set<String>()
        var matchingGroupKeys = Set<String>()
        var matchingSubgroupKeys = Set<String>()

        for entry in flatItems {
            guard case .item(let item) = entry else { continue }
            if item.displayName.lowercased().contains(lowerQuery)
                || item.resourceType.rawValue.lowercased().contains(lowerQuery)
                || item.path.lowercased().contains(lowerQuery) {
                matchingItemIds.insert(item.id)
                matchingGroupKeys.insert(item.groupKey)
                matchingSubgroupKeys.insert(item.subgroupKey)
            }
        }

        filteredItems = flatItems.filter { entry in
            switch entry {
            case .group(let group):
                return matchingGroupKeys.contains(group.key)
            case .subgroup(let subgroup):
                return matchingSubgroupKeys.contains(subgroup.key)
            case .item(let item):
                return matchingItemIds.contains(item.id)
            }
        }

        selectFirstItem()
    }

    private func selectFirstItem() {
        if let idx = filteredItems.firstIndex(where: { $0.isItem }) {
            selectedIndex = idx
        } else {
            selectedIndex = 0
        }
    }

    func invalidate() {
        searchInput.invalidate()
    }

    func render(width: Int) -> [String] {
        var lines: [String] = []
        lines.append(contentsOf: searchInput.render(width: width))
        lines.append("")

        if filteredItems.isEmpty {
            lines.append(theme.fg(.muted, "  No resources found"))
            return lines
        }

        let startIndex = max(0, min(selectedIndex - maxVisible / 2, filteredItems.count - maxVisible))
        let endIndex = min(startIndex + maxVisible, filteredItems.count)

        for idx in startIndex..<endIndex {
            let entry = filteredItems[idx]
            let isSelected = idx == selectedIndex
            switch entry {
            case .group(let group):
                let groupLine = theme.fg(.accent, theme.bold(group.label))
                lines.append(truncateToWidth("  \(groupLine)", maxWidth: width, ellipsis: ""))
            case .subgroup(let subgroup):
                let subgroupLine = theme.fg(.muted, subgroup.label)
                lines.append(truncateToWidth("    \(subgroupLine)", maxWidth: width, ellipsis: ""))
            case .item(let item):
                let cursor = isSelected ? "> " : "  "
                let checkbox: String
                var suffix = ""
                if projectMode, item.metadata.origin == "package" {
                    switch projectPackageState(item) {
                    case true:
                        checkbox = theme.fg(.success, "[+]")
                        suffix = theme.fg(.muted, "  project load")
                    case false:
                        checkbox = theme.fg(.warning, "[-]")
                        suffix = theme.fg(.muted, "  project unload")
                    case nil:
                        let enabled = item.metadata.scope == "user" ? inheritedEnabled(item) : item.enabled
                        checkbox = theme.fg(.dim, enabled ? "[x]" : "[ ]")
                        if inheritedPackageEnabled[item.id] != nil {
                            suffix = theme.fg(.dim, "  inherited global")
                        }
                    }
                } else {
                    checkbox = item.enabled ? theme.fg(.success, "[x]") : theme.fg(.dim, "[ ]")
                }
                let name = isSelected ? theme.bold(item.displayName) : item.displayName
                lines.append(truncateToWidth("\(cursor)    \(checkbox) \(name)\(suffix)", maxWidth: width, ellipsis: "..."))
            }
        }

        if startIndex > 0 || endIndex < filteredItems.count {
            lines.append(theme.fg(.dim, "  (\(selectedIndex + 1)/\(filteredItems.count))"))
        }

        return lines
    }

    func handleInput(_ data: String) {
        let kb = getKeybindings()

        if kb.matches(data, TUIKeybinding.selectUp) {
            selectedIndex = findNextItem(fromIndex: selectedIndex, direction: -1)
            return
        }
        if kb.matches(data, TUIKeybinding.selectDown) {
            selectedIndex = findNextItem(fromIndex: selectedIndex, direction: 1)
            return
        }
        if kb.matches(data, TUIKeybinding.selectPageUp) {
            guard !filteredItems.isEmpty else { return }
            var target = getSelectPageIndex(keybindings: kb, data: data, selectedIndex: selectedIndex, itemCount: filteredItems.count, pageSize: maxVisible) ?? selectedIndex
            while target < filteredItems.count, !filteredItems[target].isItem {
                target += 1
            }
            if target < filteredItems.count {
                selectedIndex = target
            }
            return
        }
        if kb.matches(data, TUIKeybinding.selectPageDown) {
            guard !filteredItems.isEmpty else { return }
            var target = getSelectPageIndex(keybindings: kb, data: data, selectedIndex: selectedIndex, itemCount: filteredItems.count, pageSize: maxVisible) ?? selectedIndex
            while target >= 0, !filteredItems[target].isItem {
                target -= 1
            }
            if target >= 0 {
                selectedIndex = target
            }
            return
        }
        if kb.matches(data, TUIKeybinding.selectCancel) {
            onCancel?()
            return
        }
        if matchesKey(data, Key.ctrl("c")) {
            onExit?()
            return
        }
        if kb.matches(data, TUIKeybinding.inputTab) {
            onSwitchScope?()
            return
        }
        if data == " " || kb.matches(data, TUIKeybinding.selectConfirm) {
            guard selectedIndex >= 0, selectedIndex < filteredItems.count else { return }
            guard case .item(let item) = filteredItems[selectedIndex] else { return }
            if projectMode, item.metadata.source == "builtin" {
                let project = settingsManager.getProjectSettings().extensions ?? []
                let inheritedEnabled = builtinGlobal[item.path] ?? true
                let current = project.last(where: { stripPatternPrefix($0) == item.path })
                let next: String?
                if current == nil { next = inheritedEnabled ? "-" : "+" }
                else if current?.hasPrefix("-") == true { next = inheritedEnabled ? "+" : nil }
                else { next = inheritedEnabled ? nil : "-" }
                let updated = project.filter { stripPatternPrefix($0) != item.path }
                    + (next.map { [$0 + item.path] } ?? [])
                settingsManager.setProjectExtensionPaths(updated)
                item.enabled = next.map { $0 == "+" } ?? inheritedEnabled
                builtinProject[item.path] = item.enabled
                refreshBuiltinFlags()
                onToggle?(item, item.enabled)
                return
            }
            if projectMode, item.metadata.origin == "package" {
                let inherited = inheritedEnabled(item)
                let next: Bool?
                switch projectPackageState(item) {
                case nil: next = !inherited
                case false: next = inherited ? true : nil
                case true: next = inherited ? nil : false
                }
                setProjectPackageState(item, enabled: next)
                item.enabled = next ?? inherited
                onToggle?(item, item.enabled)
                return
            }
            let newEnabled = !item.enabled
            toggleResource(item, enabled: newEnabled)
            item.enabled = newEnabled
            if item.metadata.origin == "package" { inheritedPackageEnabled[item.id] = newEnabled }
            if item.metadata.source == "builtin" {
                builtinGlobal[item.path] = newEnabled
                if !(settingsManager.getProjectSettings().extensions ?? []).contains(where: { stripPatternPrefix($0) == item.path }) {
                    builtinProject[item.path] = newEnabled
                }
                refreshBuiltinFlags()
            }
            onToggle?(item, newEnabled)
            return
        }

        let previousQuery = searchInput.getValue()
        searchInput.handleInput(data)
        let query = searchInput.getValue()
        if query != previousQuery { filterItems(query) }
    }

    private func refreshBuiltinFlags() {
        builtinRefreshRevision += 1
        let revision = builtinRefreshRevision
        let names = builtinGlobal.keys.map { String($0.dropFirst(BUILTIN_PATH_PREFIX.count)) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let global = try await resolveBuiltinExtensionPaths(settingsManager: settingsManager, names: names, cwd: cwd, agentDir: agentDir, projectTrusted: false)
                let project = try await resolveBuiltinExtensionPaths(settingsManager: settingsManager, names: names, cwd: cwd, agentDir: agentDir)
                guard revision == builtinRefreshRevision else { return }
                builtinGlobal = Dictionary(uniqueKeysWithValues: global.extensions.filter { $0.metadata.source == "builtin" }.map { ($0.path, $0.enabled) })
                builtinProject = Dictionary(uniqueKeysWithValues: project.extensions.filter { $0.metadata.source == "builtin" }.map { ($0.path, $0.enabled) })
                let selectedId: String?
                if filteredItems.indices.contains(selectedIndex), case .item(let item) = filteredItems[selectedIndex] { selectedId = item.id }
                else { selectedId = nil }
                let query = searchInput.getValue()
                buildFlatList()
                filterItems(query)
                if let selectedId, let index = filteredItems.firstIndex(where: {
                    if case .item(let item) = $0 { return item.id == selectedId }
                    return false
                }) { selectedIndex = index }
                requestRender?()
            } catch { requestRender?() }
        }
    }

    private func toggleResource(_ item: ResourceItem, enabled: Bool) {
        if item.metadata.origin == "top-level" {
            toggleTopLevelResource(item, enabled: enabled)
        } else {
            togglePackageResource(item, enabled: enabled)
        }
    }

    private func toggleTopLevelResource(_ item: ResourceItem, enabled: Bool) {
        let scope = projectMode ? "project" : "user"
        let settings = scope == "project"
            ? settingsManager.getProjectSettings()
            : settingsManager.getGlobalSettings()

        let current: [String]
        switch item.resourceType {
        case .extensions:
            current = settings.extensions ?? []
        case .skills:
            current = settings.skillPaths ?? []
        case .prompts:
            current = settings.prompts ?? []
        case .themes:
            current = settings.themes ?? []
        }

        let pattern = getResourcePattern(item)
        let updated = updateResourcePatterns(current: current, pattern: pattern, enabled: enabled)

        if scope == "project" {
            switch item.resourceType {
            case .extensions:
                settingsManager.setProjectExtensionPaths(updated)
            case .skills:
                settingsManager.setProjectSkillPaths(updated)
            case .prompts:
                settingsManager.setProjectPromptTemplatePaths(updated)
            case .themes:
                settingsManager.setProjectThemePaths(updated)
            }
        } else {
            switch item.resourceType {
            case .extensions:
                settingsManager.setExtensionPaths(updated)
            case .skills:
                settingsManager.setSkillPaths(updated)
            case .prompts:
                settingsManager.setPromptTemplatePaths(updated)
            case .themes:
                settingsManager.setThemePaths(updated)
            }
        }
    }

    private func togglePackageResource(_ item: ResourceItem, enabled: Bool) {
        let packages = settingsManager.getGlobalSettings().packages ?? []
        settingsManager.setPackages(updatePackageSources(packages: packages, source: item.metadata.source,
            resourceType: item.resourceType, pattern: getPackageResourcePattern(item), enabled: enabled))
    }

    private func inheritedEnabled(_ item: ResourceItem) -> Bool {
        inheritedPackageEnabled[item.id] ?? (item.metadata.scope == "user" ? item.enabled : true)
    }

    private func localPackagePath(_ source: String, scope: String) -> String? {
        let value = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let remotePrefixes = ["npm:", "git:", "github:", "http:", "https:", "ssh:", "builtin:"]
        guard !remotePrefixes.contains(where: { value.hasPrefix($0) }) else { return nil }
        if value.hasPrefix("file:"), let url = URL(string: value), url.isFileURL {
            return url.standardizedFileURL.path
        }
        let path = (value as NSString).expandingTildeInPath
        let base = URL(fileURLWithPath: getTopLevelBaseDir(scope), isDirectory: true)
        return URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL.path
    }

    private func projectPackage(_ item: ResourceItem) -> PackageSource? {
        let source = item.metadata.source
        let path = localPackagePath(source, scope: item.metadata.scope)
        return settingsManager.getProjectSettings().packages?.first { package in
            package.source == source || (path != nil && path == localPackagePath(package.source, scope: "project"))
        }
    }

    private func projectPackageState(_ item: ResourceItem) -> Bool? {
        guard case .filtered(let filter) = projectPackage(item),
              let patterns = filter[keyPath: item.resourceType.patterns] else { return nil }
        if patterns.isEmpty { return filter.autoload == false ? nil : false }
        let pattern = getPackageResourcePattern(item)
        guard let last = patterns.last(where: { stripPatternPrefix($0) == pattern }) else { return nil }
        return !(last.hasPrefix("-") || last.hasPrefix("!"))
    }

    private func setProjectPackageState(_ item: ResourceItem, enabled: Bool?) {
        let source: String
        if let package = projectPackage(item) {
            source = package.source
        } else if let path = localPackagePath(item.metadata.source, scope: item.metadata.scope) {
            let relative = relativePath(from: getTopLevelBaseDir("project"), to: path)
            source = relative.isEmpty ? "." : relative
        } else {
            source = item.metadata.source
        }
        let packages = settingsManager.getProjectSettings().packages ?? []
        settingsManager.setProjectPackages(updatePackageSources(packages: packages, source: source,
            resourceType: item.resourceType, pattern: getPackageResourcePattern(item), enabled: enabled,
            createProjectDelta: true))
    }

    private func getTopLevelBaseDir(_ scope: String) -> String {
        if scope == "project" {
            return URL(fileURLWithPath: cwd).appendingPathComponent(CONFIG_DIR_NAME).path
        }
        return agentDir
    }

    private func getResourcePattern(_ item: ResourceItem) -> String {
        if item.metadata.source == "builtin" { return item.path }
        let baseDir = getTopLevelBaseDir(item.metadata.scope)
        return relativePath(from: baseDir, to: item.path)
    }

    private func getPackageResourcePattern(_ item: ResourceItem) -> String {
        let baseDir = item.metadata.baseDir ?? URL(fileURLWithPath: item.path).deletingLastPathComponent().path
        return relativePath(from: baseDir, to: item.path)
    }
}

public final class ConfigSelectorComponent: Container {
    public override var capturesViewportInput: Bool { true }
    public override func handleInput(_ data: String) { resourceList.handleInput(data) }
    private let resourceList: ResourceList
    private let header: ConfigSelectorHeader
    private var projectMode: Bool

    public init(
        resolvedPaths: ResolvedPaths,
        settingsManager: SettingsManager,
        cwd: String,
        agentDir: String,
        onClose: @escaping () -> Void,
        onExit: @escaping () -> Void,
        requestRender: @escaping () -> Void,
        initialProjectMode: Bool = false,
        globalResolvedPaths: ResolvedPaths? = nil,
        projectModeAvailable: Bool = true
    ) {
        let groups = buildGroups(resolvedPaths)
        let initialProjectMode = initialProjectMode && projectModeAvailable
        self.projectMode = initialProjectMode
        self.header = ConfigSelectorHeader(projectMode: initialProjectMode, projectModeAvailable: projectModeAvailable)
        self.resourceList = ResourceList(groups: groups, settingsManager: settingsManager, cwd: cwd, agentDir: agentDir, projectMode: initialProjectMode, globalPaths: globalResolvedPaths ?? resolvedPaths)
        self.resourceList.requestRender = requestRender
        super.init()

        addChild(Spacer(1))
        addChild(DynamicBorder())
        addChild(Spacer(1))
        addChild(header)
        addChild(Spacer(1))

        resourceList.onCancel = onClose
        resourceList.onExit = onExit
        resourceList.onToggle = { _, _ in requestRender() }
        resourceList.onSwitchScope = { [weak self] in
            guard projectModeAvailable, let self else { return }
            self.projectMode.toggle()
            self.header.projectMode = self.projectMode
            self.resourceList.setProjectMode(self.projectMode)
            requestRender()
        }
        addChild(resourceList)

        addChild(Spacer(1))
        addChild(DynamicBorder())
    }

    public func getResourceList() -> Component {
        resourceList
    }
}
