import Darwin
import Foundation
import MacViewerMCPHelper

// macviewer-mcp: the stdio MCP server that AI apps launch. It relays
// newline-delimited JSON-RPC between the client and the running MacViewer app
// over a Unix socket that only this user can open. MacViewer implements the
// tools; this helper lists them without the app and starts the app only when a
// tool is called (see MCPHelperRelay).

signal(SIGPIPE, SIG_IGN)
if CommandLine.arguments.contains("--version") {
    print("macviewer-mcp 1")
    exit(0)
}
let relay = MCPHelperRelay(environment: .live(executablePath: CommandLine.arguments[0]))
relay.start()
while let line = readLine(strippingNewline: true) {
    if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
    relay.handle(line)
}
exit(0)
