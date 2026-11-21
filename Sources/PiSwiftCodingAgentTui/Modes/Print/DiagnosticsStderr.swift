import Darwin
import Foundation
import PiSwiftCodingAgent

func shouldUseStderrColor() -> Bool {
    let environment = ProcessInfo.processInfo.environment
    if let force = environment["FORCE_COLOR"] { return force != "0" && force != "false" }
    return environment["NO_COLOR"] == nil && environment["TERM"] != "dumb" && isatty(STDERR_FILENO) != 0
}

func writeDiagnosticsToStderr(_ diagnostics: [ResourceDiagnostic], useColor: Bool, write: (String) -> Void) {
    for diagnostic in diagnostics {
        switch diagnostic.type {
        case "error":
            write(useColor ? "\u{1B}[31mError: \(diagnostic.message)\u{1B}[39m\n" : "Error: \(diagnostic.message)\n")
        case "warning":
            write(useColor ? "\u{1B}[33mWarning: \(diagnostic.message)\u{1B}[39m\n" : "Warning: \(diagnostic.message)\n")
        default:
            write(useColor ? "\u{1B}[2m\(diagnostic.message)\u{1B}[22m\n" : "\(diagnostic.message)\n")
        }
    }
}

package func writeDiagnosticsToStderr(_ diagnostics: [ResourceDiagnostic]) {
    writeDiagnosticsToStderr(diagnostics, useColor: shouldUseStderrColor(), write: { fputs($0, stderr) })
}
