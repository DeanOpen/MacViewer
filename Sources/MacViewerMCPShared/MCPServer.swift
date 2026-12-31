import Foundation

// The parts of MacViewer's MCP server that need no app state: the tool
// definitions, the server instructions and the replies to every request except
// `tools/call`. The app and the `macviewer-mcp` helper both answer from here,
// so the helper can serve `initialize` and `tools/list` without starting the app.

/// Location of the app's socket, shared with the `macviewer-mcp` helper.
public enum MCPSocketLocation {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacViewer", isDirectory: true)
    }
    public static var path: String { directory.appendingPathComponent("mcp.sock").path }
}

public enum MCPServer {
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    /// The app's version; the helper runs from the same bundle, so it reports the same one.
    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"

    public enum Route: Equatable, Sendable {
        /// A notification or a response: nothing to send back.
        case ignore
        /// The complete response line (without a newline).
        case reply(String)
        /// A call of a known tool, which only the app can run.
        case callTool(id: JSONValue, name: String, arguments: JSONValue)
    }

    /// Routes one JSON-RPC message. `message` is nil when the line was not valid JSON.
    public static func route(_ message: JSONValue?) -> Route {
        guard let message else { return .reply(errorResponse(id: .null, code: -32700, message: "Parse error")) }
        guard case .object = message, let method = message["method"]?.stringValue else {
            if message["id"] != nil && message["method"] == nil { return .ignore } // A response to us; we send no requests.
            return .reply(errorResponse(id: message["id"] ?? .null, code: -32600, message: "Invalid request"))
        }
        guard let id = message["id"] else { return .ignore } // Notification.
        let params = message["params"] ?? .object([])

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.stringValue ?? ""
            let version = supportedProtocolVersions.contains(requested) ? requested : supportedProtocolVersions[0]
            return .reply(response(id: id, result: [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "macviewer", "title": "MacViewer", "version": .string(Self.version)],
                "instructions": .string(MCPTools.instructions),
            ]))
        case "ping":
            return .reply(response(id: id, result: .object([])))
        case "tools/list":
            return .reply(response(id: id, result: ["tools": .array(MCPTools.definitions)]))
        case "tools/call":
            guard let name = params["name"]?.stringValue else {
                return .reply(errorResponse(id: id, code: -32602, message: "Missing tool name"))
            }
            guard MCPTools.names.contains(name) else {
                return .reply(errorResponse(id: id, code: -32602, message: "Unknown tool: \(name)"))
            }
            return .callTool(id: id, name: name, arguments: params["arguments"] ?? .object([]))
        default:
            return .reply(errorResponse(id: id, code: -32601, message: "Method not found: \(method)"))
        }
    }

    public static func response(id: JSONValue, result: JSONValue) -> String {
        JSONValue.object([.init(key: "jsonrpc", value: "2.0"), .init(key: "id", value: id),
                          .init(key: "result", value: result)]).compactText
    }

    public static func errorResponse(id: JSONValue, code: Int, message: String) -> String {
        JSONValue.object([.init(key: "jsonrpc", value: "2.0"), .init(key: "id", value: id),
                          .init(key: "error", value: ["code": .int(code), "message": .string(message)])]).compactText
    }
}

public enum MCPTools {
    public static let instructions = """
    MacViewer controls a remote computer (usually Windows) over an UltraViewer-compatible session that the \
    user opened in the MacViewer app on this Mac. Typical loop: session_status → screenshot → click/type_text/press_keys \
    → screenshot to check the result. Mouse coordinates are pixels in the most recent screenshot image. \
    Input only works while the user has Control switched on in the session window; if it is off, ask the user to turn it on. \
    The ⌘/win key name sends the Windows key. Tools are refused while the user has Stopped AI agents for the session,     or when the permission the tool needs is turned off.
    """

    public static let names: Set<String> = Set(definitions.compactMap { $0["name"]?.stringValue })

    private static func tool(_ name: String, _ title: String, _ description: String,
                             properties: [(String, JSONValue)] = [], required: [String] = [],
                             readOnly: Bool = false, destructive: Bool = false) -> JSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": [
                "type": "object",
                "properties": .object(properties.map { JSONMember(key: $0.0, value: $0.1) }),
                "required": .array(required.map { .string($0) }),
                "additionalProperties": false,
            ],
            "annotations": [
                "title": .string(title),
                "readOnlyHint": .bool(readOnly),
                "destructiveHint": .bool(destructive),
                "openWorldHint": true,
            ],
        ]
    }

    private static func integer(_ description: String, minimum: Int? = nil) -> JSONValue {
        var value: JSONValue = ["type": "integer", "description": .string(description)]
        if let minimum { value = value.setting("minimum", to: .int(minimum)) }
        return value
    }

    private static func string(_ description: String, values: [String]? = nil) -> JSONValue {
        var value: JSONValue = ["type": "string", "description": .string(description)]
        if let values { value = value.setting("enum", to: .array(values.map { .string($0) })) }
        return value
    }

    public static let definitions: [JSONValue] = [
        tool("session_status", "Session status",
             "Shows whether MacViewer is connected to a remote computer, whether Control is on, the monitors, and recent partner IDs.",
             readOnly: true),
        tool("connect", "Connect to a computer",
             "Connects to a computer by its UltraViewer ID. Omit the password to use one saved in Keychain. Only works if the user allowed agents to start connections.",
             properties: [("partner_id", string("The partner ID shown in UltraViewer, digits only.")),
                          ("password", string("The partner password. Optional when it is saved on this Mac."))],
             required: ["partner_id"]),
        tool("disconnect", "Disconnect", "Ends the current remote session.", destructive: true),
        tool("screenshot", "Take a screenshot",
             "Returns the current remote screen as a JPEG. Coordinates for mouse tools refer to this image's pixels.",
             properties: [("max_width", integer("Scale the image down to at most this width. Default 1280.", minimum: 320))],
             readOnly: true),
        tool("select_monitor", "Select monitor",
             "Shows one remote monitor (see session_status), or 0 for all monitors. Requires the view-screen permission.",
             properties: [("index", integer("Monitor index.", minimum: 0))], required: ["index"]),
        tool("click", "Click",
             "Clicks at a point in the latest screenshot.",
             properties: [("x", integer("X in screenshot pixels.")), ("y", integer("Y in screenshot pixels.")),
                          ("button", string("Mouse button. Default left.", values: ["left", "right", "middle"])),
                          ("count", integer("1 for a single click, 2 for a double click. Default 1.", minimum: 1))],
             required: ["x", "y"]),
        tool("move_mouse", "Move mouse", "Moves the pointer to a point in the latest screenshot.",
             properties: [("x", integer("X in screenshot pixels.")), ("y", integer("Y in screenshot pixels."))],
             required: ["x", "y"]),
        tool("drag", "Drag", "Presses a mouse button at one point, moves to another and releases.",
             properties: [("from_x", integer("Start X.")), ("from_y", integer("Start Y.")),
                          ("to_x", integer("End X.")), ("to_y", integer("End Y.")),
                          ("button", string("Mouse button. Default left.", values: ["left", "right", "middle"]))],
             required: ["from_x", "from_y", "to_x", "to_y"]),
        tool("scroll", "Scroll", "Scrolls vertically with the mouse wheel, optionally after moving the pointer. Without x/y it scrolls under the remote pointer.",
             properties: [("direction", string("Scroll direction.", values: ["up", "down"])),
                          ("amount", integer("Wheel steps. Default 3.", minimum: 1)),
                          ("x", integer("Optional X to scroll at.")), ("y", integer("Optional Y to scroll at."))],
             required: ["direction"]),
        tool("type_text", "Type text",
             "Types text on the remote computer as Unicode, so any language works. Newlines press Enter and tabs press Tab.",
             properties: [("text", string("Text to type."))], required: ["text"]),
        tool("press_keys", "Press keys",
             "Presses a key or shortcut, e.g. \"enter\", \"ctrl+c\", \"alt+f4\", \"win+r\", \"ctrl+shift+esc\". Separate several presses with spaces.",
             properties: [("keys", string("Key combination(s).")),
                          ("repeat", integer("Times to press. Default 1.", minimum: 1))],
             required: ["keys"]),
        tool("remote_action", "Remote action", "Sends Ctrl-Alt-Delete or locks the remote screen.",
             properties: [("action", string("The action.", values: ["ctrl_alt_delete", "lock_screen"]))],
             required: ["action"]),
        tool("send_chat", "Send chat message", "Sends a chat message to the person at the remote computer. Requires the view-screen permission.",
             properties: [("text", string("Message."))], required: ["text"]),
        tool("read_chat", "Read chat", "Returns recent chat messages from this session. Requires the view-screen permission.",
             properties: [("limit", integer("Number of messages. Default 20.", minimum: 1))], readOnly: true),
        tool("set_clipboard", "Set remote clipboard",
             "Puts text on the shared clipboard so it can be pasted on the remote computer (clipboard sharing must be on). Requires the control permission.",
             properties: [("text", string("Text to share."))], required: ["text"]),
        tool("get_clipboard", "Get remote clipboard",
             "Returns the latest text copied on the remote computer during this session. Requires the view-screen permission.", readOnly: true),
    ]
}
