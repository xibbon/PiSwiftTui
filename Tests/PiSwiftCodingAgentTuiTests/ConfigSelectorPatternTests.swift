import XCTest
import Testing
import MiniTui
import PiSwiftCodingAgent
@testable import PiSwiftCodingAgentTui

final class ConfigSelectorPatternTests: XCTestCase {
    func testUpdateResourcePatternsReplacesEntry() {
        let current = ["-skills/foo", "+skills/bar", "skills/baz"]
        let updated = updateResourcePatterns(current: current, pattern: "skills/foo", enabled: true)
        XCTAssertEqual(updated, ["+skills/bar", "skills/baz", "+skills/foo"])
    }

    func testUpdatePackageSourcesAddsFilterPreservingExisting() {
        let packages: [PackageSource] = [
            .filtered(PackageFilterSource(source: "pkg", skills: ["+a"]))
        ]
        let updated = updatePackageSources(
            packages: packages,
            source: "pkg",
            resourceType: .prompts,
            pattern: "prompts/example.md",
            enabled: true
        )
        guard case .filtered(let filter) = updated.first else {
            XCTFail("Expected filtered package source")
            return
        }
        XCTAssertEqual(filter.skills ?? [], ["+a"])
        XCTAssertEqual(filter.prompts ?? [], ["+prompts/example.md"])
    }
}

@Test("keeps the selection when a cursor key leaves the query unchanged") @MainActor
func configSelectorCursorKeepsBrowsedSelection() {
    let paths = ["tool-a.ts", "tool-b.ts", "other.ts"].map { name in
        ResolvedResource(path: "/tmp/pt3/extensions/\(name)", enabled: true,
            metadata: PathMetadata(source: "npm:pi-tools", scope: "user", origin: "package", baseDir: "/tmp/pt3"))
    }
    let selector = ConfigSelectorComponent(resolvedPaths: ResolvedPaths(extensions: paths),
        settingsManager: SettingsManager.inMemory(), cwd: "/tmp/pt3", agentDir: "/tmp/pt3/agent",
        onClose: {}, onExit: {}, requestRender: {})
    let list = selector.getResourceList()
    for character in "tool" { list.handleInput(String(character)) }
    list.handleInput("\u{001B}[B")
    let selected = { stripTerminalSequences(list.render(width: 120).joined(separator: "\n"))
        .components(separatedBy: "\n").first(where: { $0.contains("tool-b.ts") && $0.contains(">") }) != nil }
    #expect(selected())
    list.handleInput("\u{001B}[D"); list.handleInput("\u{001B}[H")
    #expect(selected())
}
