import Foundation
import MacViewerMCPShared

struct MCPClientInfo: Equatable, Sendable {
    var name: String
    var version: String?
    /// The agent's executable, found from the connection rather than reported by the agent.
    var program: String? = nil
    /// One token per socket connection, so per-client state (e.g. screenshot
    /// scale) never leaks between two clients of the same trusted program.
    var sessionToken: UUID = UUID()

    static let unknown = MCPClientInfo(name: "AI agent", version: nil)

    /// Approvals are remembered per name and program, so another program
    /// cannot reuse a trusted agent's name.
    var trustKey: String { "\(name) (\(program ?? "unknown program"))" }
}

struct MCPToolResult: Equatable, Sendable {
    var content: [JSONValue]
    var isError = false

    static func text(_ text: String) -> MCPToolResult { MCPToolResult(content: [["type": "text", "text": .string(text)]]) }
    static func error(_ text: String) -> MCPToolResult {
        MCPToolResult(content: [["type": "text", "text": .string(text)]], isError: true)
    }
}

@MainActor
protocol MCPToolHost: AnyObject {
    func callTool(_ name: String, arguments: JSONValue, client: MCPClientInfo) async -> MCPToolResult
}

/// One JSON-RPC 2.0 conversation with an MCP client, as newline-delimited
/// messages. Calls are handled in order so input actions keep their sequence.
/// Everything except `tools/call` is answered by `MCPServer`, which the
/// `macviewer-mcp` helper shares.
@MainActor
final class MCPSession {
    private weak var host: (any MCPToolHost)?
    private(set) var client = MCPClientInfo.unknown

    init(host: any MCPToolHost, program: String? = nil) {
        self.host = host
        client.program = program
    }

    /// Returns the response line (without a newline), or nil for notifications.
    func handle(_ line: String) async -> String? {
        let message = try? JSONValue.parse(line)
        if let message, message["method"]?.stringValue == "initialize", message["id"] != nil,
           let info = message["params"]?["clientInfo"], let name = info["name"]?.stringValue, !name.isEmpty {
            client = MCPClientInfo(name: info["title"]?.stringValue ?? name, version: info["version"]?.stringValue,
                                   program: client.program, sessionToken: client.sessionToken)
        }
        switch MCPServer.route(message) {
        case .ignore:
            return nil
        case let .reply(text):
            return text
        case let .callTool(id, name, arguments):
            guard let host else { return MCPServer.errorResponse(id: id, code: -32603, message: "MacViewer is shutting down") }
            let result = await host.callTool(name, arguments: arguments, client: client)
            return MCPServer.response(id: id, result: ["content": .array(result.content), "isError": .bool(result.isError)])
        }
    }
}
