import Foundation
import MiniTui
import PiSwiftCodingAgent

private enum SessionScope: String {
    case current
    case all
}

public typealias SessionsLoader = @Sendable (_ onPartial: @escaping SessionListSnapshotProgress) async throws -> [SessionInfo]

package func configuredSessionDirectory(
    _ explicit: String? = nil, settingsManager: SettingsManager,
    environment: [String: String] = ProcessInfo.processInfo.environment
) -> String? {
    if let explicit { return explicit }
    if let directory = getSessionDirEnvironmentOverride(environment) { return directory }
    guard let setting = settingsManager.getSessionDir(), !setting.isEmpty else { return nil }
    return setting
}

package func sessionPickerLoaders(
    for manager: SessionManager, fallbackSessionDir: String? = nil
) -> (current: SessionsLoader, all: SessionsLoader) {
    @Sendable func directory(for cwd: String) -> String? {
        guard !manager.isPersisted(), let fallbackSessionDir else { return manager.getCustomSessionDir() }
        // The current project's default directory also permits a full profile scan.
        return SessionManager.create(cwd, fallbackSessionDir).getCustomSessionDir()
    }
    return (
        current: { onPartial in
            let cwd = manager.getCwd()
            return try await SessionManager.list(cwd, directory(for: cwd), onPartial: onPartial)
        },
        all: { onPartial in
            try await SessionManager.listAll(customSessionDir: directory(for: manager.getCwd()), onPartial: onPartial)
        }
    )
}

/// Formats a session date as a relative time string
func formatSessionDate(_ date: Date) -> String {
    formatSessionDate(date, relativeTo: Date())
}

/// Formats a session date as a relative time string, relative to a reference date
func formatSessionDate(_ date: Date, relativeTo now: Date) -> String {
    let diff = now.timeIntervalSince(date)
    let diffMins = Int(diff / 60)
    let diffHours = Int(diff / 3600)
    let diffDays = Int(diff / 86400)

    if diffMins < 1 { return "just now" }
    if diffMins < 60 { return "\(diffMins) minute\(diffMins == 1 ? "" : "s") ago" }
    if diffHours < 24 { return "\(diffHours) hour\(diffHours == 1 ? "" : "s") ago" }
    if diffDays == 1 { return "1 day ago" }
    if diffDays < 7 { return "\(diffDays) days ago" }

    let formatter = DateFormatter()
    formatter.dateStyle = .short
    return formatter.string(from: date)
}

private final class SessionSelectorHeader: Component {
    private var scope: SessionScope
    private let canRename: Bool
    private var loading = false
    private var loadProgress: (loaded: Int, total: Int)?

    init(scope: SessionScope, canRename: Bool) {
        self.scope = scope
        self.canRename = canRename
    }

    func setScope(_ scope: SessionScope) {
        self.scope = scope
    }

    func setLoading(_ loading: Bool) {
        self.loading = loading
        if !loading {
            loadProgress = nil
        }
    }

    func setProgress(loaded: Int, total: Int) {
        loadProgress = (loaded, total)
    }

    func invalidate() {}

    func render(width: Int) -> [String] {
        let title = scope == .current ? "Resume Session (Current Folder)" : "Resume Session (All)"
        let leftText = theme.bold(title)
        let scopeText: String
        if loading {
            let progressText = loadProgress.map { "\($0.loaded)/\($0.total)" } ?? "..."
            scopeText = theme.fg(.muted, "o Current Folder | ") + theme.fg(.accent, "Loading \(progressText)")
        } else {
            scopeText = scope == .current
                ? theme.fg(.accent, "* Current Folder") + theme.fg(.muted, " | o All")
                : theme.fg(.muted, "o Current Folder | ") + theme.fg(.accent, "* All")
        }
        let rightText = truncateToWidth(scopeText, maxWidth: width, ellipsis: "")
        let availableLeft = max(0, width - visibleWidth(rightText) - 1)
        let left = truncateToWidth(leftText, maxWidth: availableLeft, ellipsis: "")
        let spacing = max(0, width - visibleWidth(left) - visibleWidth(rightText))
        let hint = keyHint(.tab, "scope") + theme.fg(.muted, " · re:<pattern> regex · \"phrase\" exact")
        var lines = ["\(left)\(String(repeating: " ", count: spacing))\(rightText)",
                     truncateToWidth(hint, maxWidth: width, ellipsis: "…")]
        if canRename {
            let renameHint = rawKeyHint(selectorKeyText("app.session.rename"), "rename")
            lines.append(truncateToWidth(renameHint, maxWidth: width, ellipsis: "…"))
        }
        return lines
    }
}

final class SessionList: Component, SystemCursorAware {
    var capturesViewportInput: Bool { true }
    private var allSessions: [SessionInfo]
    private var filteredSessions: [SessionInfo]
    private var selectedIndex: Int = 0
    private var selectedPath: String?
    private var pendingSelectedPath: String?
    private var selectionTouched = false
    private let searchInput: Input
    private var showCwd = false
    var onSelect: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var onExit: (() -> Void)?
    var onToggleScope: (() -> Void)?
    var onRename: ((SessionInfo) -> Void)?
    private let maxVisible = 5
    private var searchCache: [String: (source: String, lower: String)] = [:]
    var usesSystemCursor: Bool {
        get { searchInput.usesSystemCursor }
        set { searchInput.usesSystemCursor = newValue }
    }

    init(sessions: [SessionInfo], showCwd: Bool) {
        self.allSessions = sessions
        self.filteredSessions = sessions
        self.searchInput = Input()
        self.showCwd = showCwd
        self.searchInput.onSubmit = { [weak self] _ in
            guard let self else { return }
            if let selected = self.filteredSessions[safe: self.selectedIndex] {
                self.onSelect?(selected.path)
            }
        }
    }

    func setSessions(_ sessions: [SessionInfo], showCwd: Bool, partial: Bool = false) {
        let target = selectionTouched ? (pendingSelectedPath ?? selectedPath) : nil
        allSessions = sessions
        self.showCwd = showCwd
        filterSessions(searchInput.getValue())
        if !selectionTouched {
            selectedIndex = 0
        } else if let target {
            if let index = filteredSessions.firstIndex(where: { $0.path == target }) {
                selectedIndex = index
                selectedPath = target
                pendingSelectedPath = nil
            } else if partial {
                pendingSelectedPath = target
            } else {
                pendingSelectedPath = nil
                selectedPath = filteredSessions[safe: selectedIndex]?.path
            }
        }
    }

    func resetNavigation() {
        selectedPath = nil
        pendingSelectedPath = nil
        selectionTouched = false
        selectedIndex = 0
    }

    func invalidate() {
        searchInput.invalidate()
    }

    func render(width: Int) -> [String] {
        var lines: [String] = []
        lines.append(contentsOf: searchInput.render(width: width))
        lines.append("")

        if filteredSessions.isEmpty {
            if showCwd {
                lines.append(theme.fg(.muted, "  No sessions found"))
            } else {
                let message = "  No sessions in current folder. Press \(keyText(.tab)) to view all."
                lines.append(theme.fg(.muted, truncateToWidth(message, maxWidth: width, ellipsis: "…")))
            }
            return lines
        }

        let startIndex = max(0, min(selectedIndex - maxVisible / 2, filteredSessions.count - maxVisible))
        let endIndex = min(startIndex + maxVisible, filteredSessions.count)

        for i in startIndex..<endIndex {
            let session = filteredSessions[i]
            let isSelected = i == selectedIndex

            let hasName = session.name != nil && !(session.name?.isEmpty ?? true)
            let displayText = session.name ?? session.firstMessage
            let normalizedMessage = displayText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)

            let cursor = isSelected ? theme.fg(.accent, "> ") : "  "
            let maxMsgWidth = width - 2
            let truncatedMsg = truncateToWidth(normalizedMessage, maxWidth: maxMsgWidth, ellipsis: "...")
            var styledMsg = truncatedMsg
            if hasName {
                styledMsg = theme.fg(.warning, truncatedMsg)
            }
            if isSelected {
                styledMsg = theme.bold(styledMsg)
            }
            let messageLine = cursor + styledMsg

            let modified = formatSessionDate(session.modified)
            let msgCount = "\(session.messageCount) message\(session.messageCount == 1 ? "" : "s")"
            var metadataParts = [modified, msgCount]
            if showCwd, !session.cwd.isEmpty {
                metadataParts.append(shortenPath(session.cwd))
            }
            let metadata = "  " + metadataParts.joined(separator: " · ")
            let metadataLine = theme.fg(.dim, truncateToWidth(metadata, maxWidth: width, ellipsis: ""))

            lines.append(messageLine)
            lines.append(metadataLine)
            lines.append("")
        }

        if startIndex > 0 || endIndex < filteredSessions.count {
            let scrollText = "  (\(selectedIndex + 1)/\(filteredSessions.count))"
            lines.append(theme.fg(.muted, truncateToWidth(scrollText, maxWidth: width, ellipsis: "")))
        }

        return lines
    }

    func handleInput(_ keyData: String) {
        let kb = getKeybindings()
        if kb.matches(keyData, TUIKeybinding.inputTab) {
            onToggleScope?()
            return
        }
        if let onRename, selectorKeyMatches(keyData, "app.session.rename") {
            if let selected = filteredSessions[safe: selectedIndex] {
                selectionTouched = true
                selectedPath = selected.path
                onRename(selected)
            }
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectUp) {
            selectionTouched = true
            pendingSelectedPath = nil
            selectedIndex = max(0, selectedIndex - 1)
            selectedPath = filteredSessions[safe: selectedIndex]?.path
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectDown) {
            selectionTouched = true
            pendingSelectedPath = nil
            selectedIndex = min(filteredSessions.count - 1, selectedIndex + 1)
            selectedPath = filteredSessions[safe: selectedIndex]?.path
            return
        }
        if let index = getSelectPageIndex(keybindings: kb, data: keyData, selectedIndex: selectedIndex, itemCount: filteredSessions.count, pageSize: maxVisible) {
            guard !filteredSessions.isEmpty else { return }
            selectionTouched = true
            pendingSelectedPath = nil
            selectedIndex = index
            selectedPath = filteredSessions[safe: selectedIndex]?.path
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectConfirm) {
            if let selected = filteredSessions[safe: selectedIndex] {
                onSelect?(selected.path)
            }
            return
        }
        if kb.matches(keyData, TUIKeybinding.selectCancel) {
            onCancel?()
            return
        }

        selectionTouched = true
        pendingSelectedPath = nil
        selectedPath = filteredSessions[safe: selectedIndex]?.path
        let previousQuery = searchInput.getValue()
        searchInput.handleInput(keyData)
        let query = searchInput.getValue()
        guard query != previousQuery else { return }
        filterSessions(query)
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedIndex = 0
            selectedPath = nil
            pendingSelectedPath = nil
            selectionTouched = false
        }
    }

    private func filterSessions(_ query: String) {
        let paths = Set(allSessions.map(\.path))
        searchCache = searchCache.filter { paths.contains($0.key) }
        for session in allSessions where searchCache[session.path]?.source != session.allMessagesText {
            searchCache[session.path] = (session.allMessagesText, session.allMessagesText.lowercased())
        }
        filteredSessions = filterSessionSearch(allSessions, query: query) { self.searchCache[$0.path]?.lower ?? $0.allMessagesText.lowercased() }
        selectedIndex = min(selectedIndex, max(0, filteredSessions.count - 1))
    }
}

public final class SessionSelectorComponent: Container, SelectorClosable, SystemCursorAware {
    public override var capturesViewportInput: Bool { renameInput == nil }
    public var usesSystemCursor = false {
        didSet {
            sessionList.usesSystemCursor = usesSystemCursor
            renameInput?.usesSystemCursor = usesSystemCursor
        }
    }
    public override func handleInput(_ data: String) {
        if let renameInput {
            renameInput.handleInput(data)
            requestRender()
        } else {
            sessionList.handleInput(data)
        }
    }
    private let sessionList: SessionList
    private let header: SessionSelectorHeader
    private var scope: SessionScope = .current
    private var currentSessions: [SessionInfo]?
    private var allSessions: [SessionInfo]?
    private var currentLoading = false
    private var allLoading = false
    private var currentLoadedCount = 0
    private var allLoadedCount = 0
    private let currentSessionsLoader: SessionsLoader
    private let allSessionsLoader: SessionsLoader
    private let onCancel: () -> Void
    private let requestRender: () -> Void
    private let renameSession: ((String, String) -> String?)?
    private var renameInput: Input?
    private var currentLoadTask: Task<Void, Never>?
    private var allLoadTask: Task<Void, Never>?
    private var currentGeneration = 0
    private var allGeneration = 0
    private var closed = false

    public init(
        currentSessionsLoader: @escaping SessionsLoader,
        allSessionsLoader: @escaping SessionsLoader,
        onSelect: @escaping (String) -> Void,
        onCancel: @escaping () -> Void,
        onExit: @escaping () -> Void,
        requestRender: @escaping () -> Void,
        renameSession: ((String, String) -> String?)? = nil
    ) {
        self.currentSessionsLoader = currentSessionsLoader
        self.allSessionsLoader = allSessionsLoader
        self.onCancel = onCancel
        self.requestRender = requestRender
        self.renameSession = renameSession
        self.header = SessionSelectorHeader(scope: scope, canRename: renameSession != nil)
        self.sessionList = SessionList(sessions: [], showCwd: false)
        super.init()

        sessionList.onSelect = { [weak self] path in self?.closeSelector(); onSelect(path) }
        sessionList.onCancel = { [weak self] in self?.closeSelector(); onCancel() }
        sessionList.onExit = { [weak self] in self?.closeSelector(); onExit() }
        sessionList.onToggleScope = { [weak self] in
            self?.toggleScope()
        }
        if renameSession != nil {
            sessionList.onRename = { [weak self] session in self?.showRenameInput(for: session) }
        }

        showSessionList()
        loadCurrentSessions()
    }

    private func showSessionList() {
        renameInput = nil
        clear()
        addChild(Spacer(1))
        addChild(header)
        addChild(Spacer(1))
        addChild(DynamicBorder())
        addChild(Spacer(1))
        addChild(sessionList)
        addChild(Spacer(1))
        addChild(DynamicBorder())
    }

    private func showRenameInput(for session: SessionInfo) {
        guard let renameSession, !(scope == .current ? currentLoading : allLoading) else { return }
        let input = Input()
        input.setValue(session.name ?? "")
        input.focused = true
        input.usesSystemCursor = usesSystemCursor
        renameInput = input
        let errorText = Text("", paddingX: 1, paddingY: 0)
        input.onEscape = { [weak self] in self?.showSessionList() }
        input.onSubmit = { [weak self] value in
            guard let self else { return }
            let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            if let error = renameSession(session.path, name) {
                errorText.setText(theme.fg(.error, "Failed to rename session: \(error)"))
                return
            }
            showSessionList()
            loadCurrentSessions()
            if scope == .all || allSessions != nil || allLoading { loadAllSessions() }
        }
        clear()
        addChild(Spacer(1))
        addChild(DynamicBorder())
        addChild(Text(theme.bold("Rename Session"), paddingX: 1, paddingY: 0))
        addChild(Spacer(1))
        addChild(input)
        addChild(Spacer(1))
        let hint = "\(keyText(.submit)) to save · \(keyText(.selectCancel)) to cancel"
        addChild(Text(theme.fg(.muted, hint), paddingX: 1, paddingY: 0))
        addChild(errorText)
        addChild(DynamicBorder())
        requestRender()
    }

    private func loadCurrentSessions() {
        currentLoadTask?.cancel()
        currentGeneration += 1
        let generation = currentGeneration
        currentLoading = true
        currentLoadedCount = 0
        if scope == .current { header.setLoading(true) }
        requestRender()
        currentLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sessions = try await currentSessionsLoader { [weak self] loaded, total, sessions in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed, generation == self.currentGeneration else { return }
                        guard loaded >= self.currentLoadedCount else { return }
                        self.currentLoadedCount = loaded
                        if self.scope == .current { self.header.setProgress(loaded: loaded, total: total) }
                        self.currentSessions = sessions
                        if self.scope == .current { self.sessionList.setSessions(sessions, showCwd: false, partial: true) }
                        self.requestRender()
                    }
                }
                guard !closed, generation == currentGeneration else { return }
                self.currentSessions = sessions
                currentLoadedCount = .max
                currentLoading = false
                if scope == .current {
                    self.header.setLoading(false)
                    self.sessionList.setSessions(sessions, showCwd: false)
                }
                self.requestRender()
            } catch is CancellationError { } catch {
                guard !closed, generation == currentGeneration else { return }
                currentLoading = false
                if scope == .current { header.setLoading(false); requestRender() }
            }
        }
    }

    private func loadAllSessions() {
        allLoadTask?.cancel()
        allLoading = true
        allLoadedCount = 0
        if scope == .all { header.setLoading(true) }
        requestRender()
        allGeneration += 1
        let generation = allGeneration
        allLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let sessions = try await allSessionsLoader { [weak self] loaded, total, sessions in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed, generation == self.allGeneration else { return }
                        guard loaded >= self.allLoadedCount else { return }
                        self.allLoadedCount = loaded
                        if self.scope == .all { self.header.setProgress(loaded: loaded, total: total) }
                        self.allSessions = sessions
                        if self.scope == .all { self.sessionList.setSessions(sessions, showCwd: true, partial: true) }
                        self.requestRender()
                    }
                }
                guard !closed, generation == allGeneration else { return }
                self.allSessions = sessions
                allLoadedCount = .max
                allLoading = false
                if scope == .all {
                    self.header.setLoading(false)
                    self.sessionList.setSessions(sessions, showCwd: true)
                }
                self.requestRender()
                if !currentLoading && (self.allSessions?.isEmpty ?? true) && (self.currentSessions?.isEmpty ?? true) {
                    self.closeSelector()
                    self.onCancel()
                }
            } catch is CancellationError { } catch {
                guard !closed, generation == allGeneration else { return }
                allLoading = false
                if scope == .all { header.setLoading(false); requestRender() }
            }
        }
    }

    private func toggleScope() {
        if scope == .current {
            scope = .all
            header.setScope(scope)
            sessionList.setSessions(allSessions ?? [], showCwd: true, partial: allLoading || allSessions == nil)
            if allSessions == nil {
                loadAllSessions()
            } else {
                header.setLoading(allLoading)
            }
        } else {
            scope = .current
            sessionList.setSessions(currentSessions ?? [], showCwd: false, partial: currentLoading || currentSessions == nil)
            header.setScope(scope)
            header.setLoading(currentLoading)
        }
        requestRender()
    }

    public func closeSelector() {
        guard !closed else { return }
        closed = true
        currentGeneration += 1
        allGeneration += 1
        currentLoadTask?.cancel()
        allLoadTask?.cancel()
    }

    public func getSessionList() -> Component {
        sessionList
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard index >= 0 && index < count else { return nil }
        return self[index]
    }
}

/// Each token must match one field. Separate tokens can match separate fields.
func filterSessionSearch(_ sessions: [SessionInfo], query: String, messageText: (SessionInfo) -> String = { $0.allMessagesText.lowercased() }) -> [SessionInfo] {
    let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !query.isEmpty else { return sessions }
    func normalized(_ text: String) -> String { text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    var regex: NSRegularExpression?
    var tokens: [(value: String, phrase: Bool)] = []
    if query.hasPrefix("re:") {
        let pattern = String(query.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, let parsed = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        regex = parsed
    } else {
        var buffer = ""
        var quoted = false
        func flush(_ phrase: Bool) {
            let text = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { tokens.append((text.lowercased(), phrase)) }
            buffer = ""
        }
        for char in query {
            if char == "\"" { flush(quoted); quoted.toggle() }
            else if char.isWhitespace && !quoted { flush(false) }
            else { buffer.append(char) }
        }
        if quoted { tokens = query.split(whereSeparator: \.isWhitespace).map { (String($0).lowercased(), false) } }
        else { flush(false) }
    }
    func score(_ session: SessionInfo) -> Double? {
        let name = session.name ?? ""
        if let regex {
            func matches(_ value: String) -> Bool { regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil }
            if matches(name) { return 0 }
            return [session.id, session.allMessagesText, session.cwd].contains(where: matches) ? 1_000_000 : nil
        }
        var total = 0.0
        for token in tokens {
            let value = token.phrase ? normalized(token.value) : token.value
            let lowerName = token.phrase ? normalized(name) : name.lowercased()
            let cwd = token.phrase ? normalized(session.cwd) : session.cwd.lowercased()
            let messages = token.phrase ? normalized(messageText(session)) : messageText(session)
            if lowerName.contains(value) { total += Double(MiniTui.fuzzyMatch(value, lowerName).score); continue }
            if session.id.lowercased().contains(value) || messages.contains(value) || cwd.contains(value) { total += 1_000_000; continue }
            guard !token.phrase else { return nil }
            let matches = [name, session.cwd].map { MiniTui.fuzzyMatch(value, $0) }.filter(\.matches)
            guard let best = matches.map(\.score).min() else { return nil }
            total += 2_000_000 + Double(best)
        }
        return total
    }
    return sessions.enumerated().compactMap { index, session -> (SessionInfo, Double, Int)? in
        score(session).map { (session, $0, index) }
    }.sorted {
        if $0.1 != $1.1 { return $0.1 < $1.1 }
        if $0.0.modified != $1.0.modified { return $0.0.modified > $1.0.modified }
        return $0.2 < $1.2
    }.map { $0.0 }
}
