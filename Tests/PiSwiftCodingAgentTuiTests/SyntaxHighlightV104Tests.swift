import Testing
import PiSwiftCodingAgent
@testable import PiSwiftCodingAgentTui

// pi-mono v1.6.0 syntax-highlight.test.ts:110-130 (#10143, #11092).
@MainActor @Suite(.serialized) struct SyntaxHighlightV104Tests {
@Test func syntaxHighlightColorsEachPythonDocstringLine() {
    let priorTheme = theme.name
    initTheme("dark")
    defer { initTheme(priorTheme) }
    let code = "\"\"\"\nline one\n\nline two\n\"\"\"\nafter"
    let expected = [
        theme.fg(.syntaxString, "\"\"\""),
        theme.fg(.syntaxString, "line one"),
        "",
        theme.fg(.syntaxString, "line two"),
        theme.fg(.syntaxString, "\"\"\""),
        theme.fg(.text, "after"),
    ]

    #expect(PiSwiftCodingAgentTui.highlightCode(code, lang: "python") == expected)
    #expect(getMarkdownTheme().highlightCode?(code, "python") == expected)
}

@Test("colors unscoped highlighted code with the theme foreground")
func colorsUnscopedHighlightedCodeWithThemeForeground() {
    let priorTheme = theme.name
    initTheme("light")
    defer { initTheme(priorTheme) }
    let lines = PiSwiftCodingAgentTui.highlightCode("plainIdentifier\nconst answer = 42;", lang: "typescript")
    #expect(lines[0] == theme.fg(.text, "plainIdentifier"))
    // The Swift scanner splits identifiers, spaces, and operators into separate spans.
    #expect(lines[1].contains(theme.fg(.text, "answer")))
    #expect(getMarkdownTheme().codeBlock("plainIdentifier") == theme.fg(.mdCodeBlock, "plainIdentifier"))
    #expect(PiSwiftCodingAgentTui.highlightCode("plainIdentifier", lang: "unknown-language") == [theme.fg(.mdCodeBlock, "plainIdentifier")])
    #expect(PiSwiftCodingAgentTui.highlightCode("plainIdentifier") == [theme.fg(.mdCodeBlock, "plainIdentifier")])
}
}
