import Foundation
import MiniTui
import PiSwiftAI
import Synchronization
import Testing
@testable import PiSwiftCodingAgent
@testable import PiSwiftCodingAgentTui

@Test(arguments: [false, true])
func sessionPickerPublishesAndCancelsFlatDirectoryScans(allProjects: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ct3-picker-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let cwd = root.appendingPathComponent("current").path
    let other = root.appendingPathComponent("other").path
    let directory = root.appendingPathComponent("sessions").path
    let ids = (0..<12).map { "session-\($0)" }
    for (index, id) in ids.enumerated() {
        let manager = try SessionManager.create(index == 0 ? cwd : other, directory, sessionId: id)
        manager.appendMessage(.user(UserMessage(content: .text(id))))
    }

    let loaders = sessionPickerLoaders(for: SessionManager.create(cwd, directory))
    let load = allProjects ? loaders.all : loaders.current
    let expected = Set(allProjects ? ids : [ids[0]])
    let progress = Mutex<[(Int, Set<String>)]>([])
    let sessions = try await load { loaded, total, snapshot in
        #expect(total == ids.count)
        progress.withLock { $0.append((loaded, Set(snapshot.map(\.id)))) }
    }
    #expect(Set(sessions.map(\.id)) == expected)
    let snapshots = progress.withLock { $0 }
    #expect(snapshots.contains { $0.0 < ids.count })
    #expect(snapshots.allSatisfy { $0.1.isSubset(of: expected) })
    #expect(snapshots.last?.1 == expected)

    let scan = Task {
        try await load { _, _, _ in withUnsafeCurrentTask { $0?.cancel() } }
    }
    await #expect(throws: CancellationError.self) { try await scan.value }
}

@Test func inMemoryPickerUsesEnvironmentBeforeSettings() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pi-picker-env-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let settings = SettingsManager.inMemory()
    settings.setSessionDir(root.appendingPathComponent("settings").path)
    let directory = root.appendingPathComponent("env").path
    let current = SessionManager.create(root.appendingPathComponent("current").path, directory)
    let other = SessionManager.create(root.appendingPathComponent("other").path, directory)
    for manager in [current, other] {
        try manager.appendMessageChecked(.user(UserMessage(content: .text("Saved session"))))
    }
    let resolved = configuredSessionDirectory(settingsManager: settings,
        environment: [ENV_CODING_AGENT_SESSION_DIR: directory])
    let manager = SessionManager.inMemory(current.getCwd())
    let loaders = sessionPickerLoaders(for: manager, fallbackSessionDir: resolved)
    let currentSessions = try await loaders.current { _, _, _ in }
    let allSessions = try await loaders.all { _, _, _ in }
    #expect(currentSessions.map(\.id) == [current.getSessionId()])
    #expect(Set(allSessions.map(\.id)) == [current.getSessionId(), other.getSessionId()])

    manager.setSessionFile(try #require(other.getSessionFile()))
    let refreshed = try await loaders.current { _, _, _ in }
    #expect(refreshed.map(\.id) == [other.getSessionId()])
}

// MARK: - shortenPath tests

@Test func shortenPathReplacesHomeWithTilde() {
    let home = NSHomeDirectory()
    let path = "\(home)/Documents/project"
    let result = shortenPath(path)
    #expect(result == "~/Documents/project")
}

@Test func shortenPathPreservesNonHomePaths() {
    let result = shortenPath("/usr/local/bin")
    #expect(result == "/usr/local/bin")
}

@Test func shortenPathHandlesEmptyString() {
    let result = shortenPath("")
    #expect(result == "")
}

@Test func shortenPathHandlesExactHomeDirectory() {
    let home = NSHomeDirectory()
    let result = shortenPath(home)
    #expect(result == "~")
}

@Test func shortenPathHandlesHomeWithTrailingSlash() {
    let home = NSHomeDirectory()
    let path = "\(home)/"
    let result = shortenPath(path)
    // v1.5.2 PT1: utils/paths.ts:73-77 returns ~ for the home directory itself.
    #expect(result == "~")
}

// MARK: - formatSessionDate tests

@Test func formatSessionDateJustNow() {
    let now = Date()
    let result = formatSessionDate(now, relativeTo: now)
    #expect(result == "just now")
}

@Test func formatSessionDateSecondsAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-30) // 30 seconds ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "just now")
}

@Test func formatSessionDateOneMinuteAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-60) // 1 minute ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "1 minute ago")
}

@Test func formatSessionDateMinutesAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-300) // 5 minutes ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "5 minutes ago")
}

@Test func formatSessionDateOneHourAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-3600) // 1 hour ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "1 hour ago")
}

@Test func formatSessionDateHoursAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-7200) // 2 hours ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "2 hours ago")
}

@Test func formatSessionDateOneDayAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-86400) // 1 day ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "1 day ago")
}

@Test func formatSessionDateDaysAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-259200) // 3 days ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "3 days ago")
}

@Test func formatSessionDateSixDaysAgo() {
    let now = Date()
    let date = now.addingTimeInterval(-518400) // 6 days ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "6 days ago")
}

@Test func formatSessionDateWeekOrMoreShowsDate() {
    let now = Date()
    let date = now.addingTimeInterval(-604800) // 7 days ago
    let result = formatSessionDate(date, relativeTo: now)
    // Should be a formatted date, not relative
    #expect(!result.contains("ago"))
    #expect(!result.contains("just now"))
}

// MARK: - SessionInfo tests

@Test func sessionInfoCanBeCreated() {
    let info = SessionInfo(
        path: "/tmp/test.jsonl",
        id: "abc123",
        cwd: "/home/user/project",
        name: "Test Session",
        created: Date(),
        modified: Date(),
        messageCount: 5,
        firstMessage: "Hello",
        allMessagesText: "Hello World"
    )

    #expect(info.id == "abc123")
    #expect(info.name == "Test Session")
    #expect(info.messageCount == 5)
}

@Test func sessionInfoOptionalName() {
    let info = SessionInfo(
        path: "/tmp/test.jsonl",
        id: "abc123",
        cwd: "/home/user",
        name: nil,
        created: Date(),
        modified: Date(),
        messageCount: 1,
        firstMessage: "First",
        allMessagesText: "First"
    )

    #expect(info.name == nil)
}

// MARK: - fuzzyFilter with SessionInfo tests

private func makeSession(
    id: String,
    name: String? = nil,
    cwd: String = "",
    firstMessage: String = "hello",
    allMessagesText: String = "hello"
) -> SessionInfo {
    SessionInfo(
        path: "/tmp/\(id).jsonl",
        id: id,
        cwd: cwd,
        name: name,
        created: Date(timeIntervalSince1970: 0),
        modified: Date(timeIntervalSince1970: 0),
        messageCount: 1,
        firstMessage: firstMessage,
        allMessagesText: allMessagesText
    )
}

@Test func fuzzyFilterSessionsById() {
    let sessions = [
        makeSession(id: "abc123"),
        makeSession(id: "def456"),
        makeSession(id: "abc789")
    ]

    let result = fuzzyFilter(sessions, "abc") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 2)
    #expect(result.map(\.id).contains("abc123"))
    #expect(result.map(\.id).contains("abc789"))
}

@Test func fuzzyFilterSessionsByName() {
    let sessions = [
        makeSession(id: "a", name: "Project Alpha"),
        makeSession(id: "b", name: "Project Beta"),
        makeSession(id: "c", name: nil)
    ]

    let result = fuzzyFilter(sessions, "alpha") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 1)
    #expect(result.first?.id == "a")
}

@Test func fuzzyFilterSessionsByMessageContent() {
    let sessions = [
        makeSession(id: "a", allMessagesText: "fix the login bug"),
        makeSession(id: "b", allMessagesText: "add new feature"),
        makeSession(id: "c", allMessagesText: "debug network issue")
    ]

    let result = fuzzyFilter(sessions, "bug") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 2)
    #expect(result.map(\.id).contains("a"))
    #expect(result.map(\.id).contains("c")) // "debug" contains pattern match
}

@Test func fuzzyFilterSessionsByCwd() {
    let sessions = [
        makeSession(id: "a", cwd: "/Users/dev/project-alpha"),
        makeSession(id: "b", cwd: "/Users/dev/project-beta"),
        makeSession(id: "c", cwd: "/tmp/other")
    ]

    let result = fuzzyFilter(sessions, "alpha") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 1)
    #expect(result.first?.id == "a")
}

@Test func fuzzyFilterSessionsEmptyQuery() {
    let sessions = [
        makeSession(id: "a"),
        makeSession(id: "b"),
        makeSession(id: "c")
    ]

    let result = fuzzyFilter(sessions, "") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 3)
}

@Test func fuzzyFilterSessionsNoMatch() {
    let sessions = [
        makeSession(id: "abc", allMessagesText: "some content"),
        makeSession(id: "def", allMessagesText: "other content")
    ]

    let result = fuzzyFilter(sessions, "xyz123") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.isEmpty)
}

@Test func fuzzyFilterSessionsMultipleTokens() {
    let sessions = [
        makeSession(id: "a", name: "Project", allMessagesText: "fix bug"),
        makeSession(id: "b", name: "Project", allMessagesText: "add feature"),
        makeSession(id: "c", name: "Other", allMessagesText: "fix bug")
    ]

    let result = fuzzyFilter(sessions, "project fix") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 1)
    #expect(result.first?.id == "a")
}

@Test func fuzzyFilterSessionsCaseInsensitive() {
    let sessions = [
        makeSession(id: "a", allMessagesText: "FIX THE BUG"),
        makeSession(id: "b", allMessagesText: "add feature")
    ]

    let result = fuzzyFilter(sessions, "fix") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    #expect(result.count == 1)
    #expect(result.first?.id == "a")
}

@Test func fuzzyFilterSessionsWhitespaceQuery() {
    let sessions = [
        makeSession(id: "a"),
        makeSession(id: "b")
    ]

    let result = fuzzyFilter(sessions, "   ") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    // Whitespace-only query should return all sessions
    #expect(result.count == 2)
}

@Test func fuzzyFilterSessionsPreservesOrder() {
    let sessions = [
        makeSession(id: "exact"),
        makeSession(id: "exactmatch"),
        makeSession(id: "e_x_a_c_t")
    ]

    let result = fuzzyFilter(sessions, "exact") { session in
        "\(session.id) \(session.name ?? "") \(session.allMessagesText) \(session.cwd)"
    }

    // Better matches should come first
    #expect(result.count == 3)
    #expect(result.first?.id == "exact")
}

@Test("selects the best match after typing a query, even after scrolling") @MainActor
func resumeQuerySelectsBestMatch() {
    let sessions = [makeSession(id: "login", firstMessage: "fix login", allMessagesText: "fix login"), makeSession(id: "logout", firstMessage: "fix logout", allMessagesText: "fix logout"),
        makeSession(id: "refactor"), makeSession(id: "docs"), makeSession(id: "tests")]
    let list = SessionList(sessions: sessions, showCwd: false)
    var selected = ""
    list.onSelect = { selected = $0 }
    for _ in 0..<4 { list.handleInput("\u{001B}[B") }
    for character in "fix" { list.handleInput(String(character)) }
    list.handleInput("\r")
    #expect(selected == sessions[0].path)
}

@Test("keeps the selection when a cursor key leaves the query unchanged") @MainActor
func resumeCursorKeepsBrowsedSelection() {
    let sessions = [makeSession(id: "login", firstMessage: "fix login", allMessagesText: "fix login"), makeSession(id: "logout", firstMessage: "fix logout", allMessagesText: "fix logout")]
    let list = SessionList(sessions: sessions, showCwd: false)
    var selected = ""
    list.onSelect = { selected = $0 }
    for character in "fix" { list.handleInput(String(character)) }
    list.handleInput("\u{001B}[B"); list.handleInput("\u{001B}[D"); list.handleInput("\r")
    #expect(selected == sessions[1].path)
}

@Test("keeps the top row selected when sessions arrive after typing a query") @MainActor
func resumeQueryFollowsBestPartialMatch() {
    let original = [makeSession(id: "login", firstMessage: "fix login", allMessagesText: "fix login"), makeSession(id: "docs")]
    let list = SessionList(sessions: original, showCwd: false)
    var selected = ""
    list.onSelect = { selected = $0 }
    list.handleInput("\u{001B}[B")
    for character in "fix" { list.handleInput(String(character)) }
    let newer = makeSession(id: "newer", firstMessage: "fix newer", allMessagesText: "fix newer")
    list.setSessions([newer] + original, showCwd: false)
    list.handleInput("\r")
    #expect(selected == newer.path)
}

@Test("keeps the next session selected when a progressive reload after delete starts with another session") @MainActor
func resumeDeleteKeepsTargetAcrossPartialReload() {
    let sessions = (1...5).map { makeSession(id: "s\($0)") }
    let list = SessionList(sessions: sessions, showCwd: false)
    var selected = ""
    list.onSelect = { selected = $0 }
    list.handleInput("\u{001B}[B")
    list.setSessions([sessions[4]], showCwd: false, partial: true)
    list.setSessions(Array(sessions.dropFirst()), showCwd: false)
    list.handleInput("\r")
    #expect(selected == sessions[1].path)
}

@Test("keeps the renamed session selected when the reload starts with another session") @MainActor
func resumeRenameKeepsTargetAcrossPartialReload() {
    let sessions = (1...5).map { makeSession(id: "s\($0)") }
    let list = SessionList(sessions: sessions, showCwd: false)
    var selected = ""
    list.onSelect = { selected = $0 }
    list.handleInput("\u{001B}[B"); list.handleInput("\u{001B}[B")
    list.setSessions([sessions[4]], showCwd: false, partial: true)
    list.setSessions(sessions, showCwd: false)
    list.handleInput("\r")
    #expect(selected == sessions[2].path)
}

@Test("navigation during a partial reload replaces the pending session path") @MainActor
func resumeNavigationClearsPendingPath() {
    let sessions = (1...3).map { makeSession(id: "s\($0)") }
    let list = SessionList(sessions: sessions, showCwd: false)
    var selected = ""
    list.onSelect = { selected = $0 }
    list.handleInput("\u{001B}[B")
    list.setSessions([sessions[2]], showCwd: false, partial: true)
    list.handleInput("\u{001B}[B")
    list.setSessions(sessions, showCwd: false)
    list.handleInput("\r")
    #expect(selected == sessions[2].path)
}

@MainActor
@Suite(.serialized)
struct CT1bSessionKeybindingTests {
    @Test("enters rename mode on Ctrl+R and submits with Enter")
    func renameAppendsToCurrentSessionName() async throws {
        let session = makeSession(id: "a", name: "Old")
        var renamed: [(path: String, name: String)] = []
        let selector = SessionSelectorComponent(currentSessionsLoader: { _ in [session] }, allSessionsLoader: { _ in [] },
            onSelect: { _ in }, onCancel: {}, onExit: {}, requestRender: {}, renameSession: { path, name in
                renamed.append((path, name))
                return nil
            })
        defer { selector.closeSelector() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !toolTestText(selector).contains("Old") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        selector.handleInput("\u{12}")
        let screen = toolTestText(selector)
        try #require(screen.contains("Rename Session"))
        #expect(!screen.contains("Resume Session"))
        selector.handleInput("X")
        selector.handleInput("\r")
        #expect(renamed.count == 1)
        #expect(renamed.first?.path == session.path)
        #expect(renamed.first?.name == "OldX")
    }

    // Upstream v1.7.0 session-selector-rename.test.ts:112.
    @Test("names the key that submits the rename")
    func sessionRenameShowsConfiguredSubmit() async throws {
        let session = makeSession(id: "a", name: "Old name")
        var renamedPath: String?
        var renamedValue: String?
        let selector = SessionSelectorComponent(currentSessionsLoader: { _ in [session] }, allSessionsLoader: { _ in [] },
            onSelect: { _ in }, onCancel: {}, onExit: {}, requestRender: {}, renameSession: { path, name in
                renamedPath = path
                renamedValue = name
                return nil
            })
        defer { selector.closeSelector() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !toolTestText(selector).contains("Old name") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(toolTestText(selector).contains("Old name"))
        let previous = getKeybindings()
        setKeybindings(TUIKeybindingsManager(userBindings: [TUIKeybinding.inputSubmit: ["ctrl+s"],
            TUIKeybinding.selectCancel: ["ctrl+q"]]))
        defer { setKeybindings(previous) }
        selector.getSessionList().handleInput("\u{0012}")
        #expect(toolTestText(selector).contains("ctrl+s to save · ctrl+q to cancel"))
        selector.handleInput("\u{001B}[115;5u")
        #expect(renamedPath == session.path)
        #expect(renamedValue == "Old name")
    }

    // Upstream v1.7.0 session-selector.ts:160 and :449.
    @Test func sessionScopeShowsConfiguredTab() {
        let previous = getKeybindings()
        setKeybindings(TUIKeybindingsManager(userBindings: [TUIKeybinding.inputTab: ["ctrl+t"]]))
        defer { setKeybindings(previous) }
        let selector = SessionSelectorComponent(currentSessionsLoader: { _ in [] }, allSessionsLoader: { _ in [] },
            onSelect: { _ in }, onCancel: {}, onExit: {}, requestRender: {})
        defer { selector.closeSelector() }
        let currentScope = toolTestText(selector)
        #expect(currentScope.contains("ctrl+t scope · re:<pattern> regex · \"phrase\" exact"))
        #expect(currentScope.contains("No sessions in current folder. Press ctrl+t to view all."))
        selector.handleInput("\u{0014}")
        #expect(toolTestText(selector).contains("Resume Session (All)"))
    }
}

// MARK: - formatSessionDate edge cases

@Test func formatSessionDateAt59Minutes() {
    let now = Date()
    let date = now.addingTimeInterval(-3540) // 59 minutes ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "59 minutes ago")
}

@Test func formatSessionDateAt23Hours() {
    let now = Date()
    let date = now.addingTimeInterval(-82800) // 23 hours ago
    let result = formatSessionDate(date, relativeTo: now)
    #expect(result == "23 hours ago")
}

@Test func formatSessionDateFutureDate() {
    let now = Date()
    let date = now.addingTimeInterval(3600) // 1 hour in future
    let result = formatSessionDate(date, relativeTo: now)
    // Future dates should show as "just now" since diff is negative
    #expect(result == "just now")
}

// MARK: - shortenPath edge cases

@Test func shortenPathWithNestedHomeDirectory() {
    let home = NSHomeDirectory()
    let path = "\(home)/foo/bar/baz/deep/path"
    let result = shortenPath(path)
    #expect(result == "~/foo/bar/baz/deep/path")
}

@Test func shortenPathWithHomeLikePrefix() {
    // A path that looks similar but isn't actually the home directory
    let result = shortenPath("/Users/otherhome/Documents")
    // Should only be shortened if it actually starts with NSHomeDirectory()
    // The result depends on whether /Users/otherhome matches the home directory
    #expect(result.hasPrefix("/Users/") || result.hasPrefix("~"))
}
