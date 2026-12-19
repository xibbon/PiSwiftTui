# PiSwiftTui

`PiSwiftTui` is the macOS terminal companion package for `PiSwift`. It contains
the `PiSwiftCodingAgentTui` library and the `pi-coding-agent` executable, while
the mobile-safe agent libraries remain in the sibling `../PiSwift` package.

It depends on the sibling `../PiSwift` and `../MiniTui` packages.

For `pi durable`, see the [PiSwiftCodingAgentDurable README](https://github.com/xibbon/PiSwift/blob/main/Sources/PiSwiftCodingAgentDurable/README.md).

Run the moved test suites with:

```sh
swift test
```

Build or install the executable and extension SDK with:

```sh
make build
make install
```

## Diagnostic files

These files are off by default. To enable a file, set its environment
variable before you start the CLI. To stop recording, unset the variable
and restart the CLI. This does not delete existing files.

| Environment variable | File | Contents |
| --- | --- | --- |
| `PI_TUI_CRASH_LOG=1` | `pi-tui-crash.log` | The rendered screen when a line exceeds the terminal width |
| `PI_TUI_DEBUG_REDRAW=1` | `pi-tui-debug.log` | Reasons for full screen redraws |
| `PI_TUI_WRITE_LOG=<path>` | The specified file or a new file in the specified directory | Terminal output |
| `PI_MCP_LOG=1` | `mcp.log` | MCP server messages |

The CLI uses the agent directory (default `~/.pi/agent`) unless you supply
a path. These files can contain private data.

The CLI also keeps up to five records in `crashes.json` for recovery notices
and bug reports. The settings above do not affect these records or
[temporary command output](../PiSwift/README.md#temporary-command-output).

## Google AI Ultra

To enable the plan in this sample, supply your application's approved Google OAuth
Desktop client. Google's approval for pi's client applies only to pi. Set both
`PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_ID` and `PI_SWIFT_GOOGLE_AI_ULTRA_CLIENT_SECRET`
in the environment of `pi-coding-agent`. If either value is absent or empty, the
sample offers its usual eight OAuth accounts. The sample reads the two values once and
then removes both variables from its environment, so that the commands the agent starts
do not get the client secret.

Run `/login google-ai-ultra` and sign in with the Google account that has the plan.
Google ends the sign-in after seven days. To sign in again, run `/login`.

Google's plan shares one monthly allowance across Gemini 4 Hydrogen, Gemini 4
Neon, Gemini 4 Carbon, and Gemini 3.5 Flash-Lite. When the allowance runs out,
Google can supply a reset time. Google may log and review prompts and responses
under its [Unpaid Services terms](https://ai.google.dev/gemini-api/terms#unpaid-services).
For separate API-key billing, select **Google** under API keys in `/login` or set
`GEMINI_API_KEY`.
