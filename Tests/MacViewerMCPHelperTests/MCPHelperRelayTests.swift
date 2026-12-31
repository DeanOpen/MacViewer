import Darwin
import Foundation
import MacViewerMCPHelper
import MacViewerMCPShared
import Testing

/// A fake MacViewer: the socket "appears" only after the helper launches the app.
private final class FakeApp: @unchecked Sendable {
    private let lock = NSLock()
    private var output: [String] = []
    private var launches = 0
    private var running: Bool
    private let canLaunch: Bool
    private let appearsOnLaunch: Bool
    /// The helper's end of the socket pair, handed out once on connect.
    private var helperEnd: Int32?
    let appEnd: Int32?

    init(running: Bool = false, canLaunch: Bool = true, appearsOnLaunch: Bool = true) {
        self.running = running
        self.canLaunch = canLaunch
        self.appearsOnLaunch = appearsOnLaunch
        var fds: [Int32] = [-1, -1]
        if socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 {
            helperEnd = fds[0]
            appEnd = fds[1]
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        } else {
            appEnd = nil
        }
    }

    deinit { if let appEnd { close(appEnd) } }

    var lines: [String] { lock.withLock { output } }
    var launchCount: Int { lock.withLock { launches } }

    func environment(timeout: TimeInterval = 1) -> MCPHelperRelay.Environment {
        var environment = MCPHelperRelay.Environment(
            connect: { [self] in
                lock.withLock {
                    guard running, let fd = helperEnd else { return nil }
                    helperEnd = nil
                    return fd
                }
            },
            launchApp: { [self] in
                lock.withLock {
                    launches += 1
                    if canLaunch && appearsOnLaunch { running = true }
                    return canLaunch
                }
            },
            write: { [self] line in lock.withLock { output.append(line) } })
        environment.launchTimeout = timeout
        environment.pollInterval = 0.02
        return environment
    }

    /// Reads newline-delimited lines the helper sent to the app.
    func receive(_ count: Int) -> [String] {
        guard let appEnd else { return [] }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.filter({ $0 == 0x0a }).count < count {
            let read = Darwin.read(appEnd, &chunk, chunk.count)
            guard read > 0 else { break }
            buffer.append(contentsOf: chunk[0..<read])
        }
        return String(decoding: buffer, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    func reply(_ line: String) {
        guard let appEnd else { return }
        _ = (line + "\n").withCString { Darwin.write(appEnd, $0, strlen($0)) }
    }

    func waitForOutput(_ count: Int) -> [String] {
        let deadline = Date().addingTimeInterval(2)
        while lines.count < count && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        return lines
    }
}

private let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"claude-code","version":"2"}}}"#
private let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
private let list = #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
private let call = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"session_status","arguments":{}}}"#

struct MCPHelperRelayTests {
    @Test("Starting the helper and listing tools never launches MacViewer")
    func offlineHandshake() throws {
        let app = FakeApp()
        let relay = MCPHelperRelay(environment: app.environment())
        relay.start()
        relay.handle(initialize)
        relay.handle(initialized)
        relay.handle(list)
        relay.handle(#"{"jsonrpc":"2.0","id":"p","method":"ping"}"#)
        #expect(app.launchCount == 0)

        let lines = app.lines
        #expect(lines.count == 3) // The notification gets no reply.
        let hello = try JSONValue.parse(lines[0])
        #expect(hello["id"] == 1)
        #expect(hello["result"]?["protocolVersion"] == "2025-03-26")
        #expect(hello["result"]?["serverInfo"]?["name"] == "macviewer")
        #expect(hello["result"]?["capabilities"]?["tools"] != nil)
        #expect(hello["result"]?["instructions"]?.stringValue == MCPTools.instructions)

        let tools = try JSONValue.parse(lines[1])
        #expect(tools["id"] == 2)
        #expect(tools["result"]?["tools"]?.arrayValue == MCPTools.definitions)
        #expect(try JSONValue.parse(lines[2])["result"] == .object([]))
    }

    @Test("Unknown tools and methods are refused without launching MacViewer")
    func offlineErrors() throws {
        let app = FakeApp()
        let relay = MCPHelperRelay(environment: app.environment())
        relay.handle(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"format_disk"}}"#)
        relay.handle(#"{"jsonrpc":"2.0","id":5,"method":"resources/list"}"#)
        relay.handle("{not json")
        #expect(app.launchCount == 0)
        let codes = try app.lines.map { try JSONValue.parse($0)["error"]?["code"] }
        #expect(codes == [-32602, -32601, -32700])
    }

    @Test("A tool call fails with the unavailable message when MacViewer cannot be started")
    func cannotLaunch() throws {
        let app = FakeApp(canLaunch: false)
        let relay = MCPHelperRelay(environment: app.environment())
        relay.handle(initialize)
        relay.handle(call)
        #expect(app.launchCount == 1)
        let reply = try JSONValue.parse(try #require(app.lines.last))
        #expect(reply["id"] == 3)
        #expect(reply["error"]?["code"] == -32000)
        #expect(reply["error"]?["message"]?.stringValue == MCPHelperRelay.unavailableMessage)
    }

    @Test("When the socket never appears, the call times out and the next call does not wait again")
    func socketNeverAppears() throws {
        let app = FakeApp(appearsOnLaunch: false)
        let relay = MCPHelperRelay(environment: app.environment(timeout: 0.2))
        let started = Date()
        relay.handle(call)
        #expect(Date().timeIntervalSince(started) >= 0.2)
        relay.handle(call.replacingOccurrences(of: #""id":3"#, with: #""id":4"#))
        #expect(app.launchCount == 1)
        let replies = try app.lines.map { try JSONValue.parse($0) }
        #expect(replies.map { $0["id"] } == [3, 4])
        #expect(replies.allSatisfy { $0["error"]?["message"]?.stringValue == MCPHelperRelay.unavailableMessage })
    }

    @Test("The first tool call launches MacViewer, replays initialize and relays the call")
    func launchOnCall() throws {
        let app = FakeApp()
        let relay = MCPHelperRelay(environment: app.environment())
        relay.handle(initialize)
        relay.handle(initialized)
        relay.handle(list)
        #expect(app.launchCount == 0)
        relay.handle(call)
        #expect(app.launchCount == 1)

        let received = app.receive(2)
        #expect(received.count == 2)
        let replay = try JSONValue.parse(received[0])
        #expect(replay["method"] == "initialize")
        #expect(replay["id"]?.stringValue == MCPHelperRelay.replayID)
        #expect(replay["params"]?["clientInfo"]?["name"] == "claude-code")
        #expect(received[1] == call)

        // The app's reply to the replayed initialize is dropped; the call's reply is relayed.
        app.reply(#"{"jsonrpc":"2.0","id":"\#(MCPHelperRelay.replayID)","result":{}}"#)
        app.reply(#"{"jsonrpc":"2.0","id":3,"result":{"content":[],"isError":false}}"#)
        let lines = app.waitForOutput(3)
        #expect(lines.count == 3)
        #expect(try JSONValue.parse(lines[2])["id"] == 3)
    }

    @Test("When MacViewer is already listening, everything is relayed unchanged")
    func alreadyRunning() {
        let app = FakeApp(running: true)
        let relay = MCPHelperRelay(environment: app.environment())
        relay.start()
        relay.handle(initialize)
        relay.handle(list)
        #expect(app.receive(2) == [initialize, list])
        #expect(app.lines.isEmpty)
        #expect(app.launchCount == 0)
    }

    @Test("Only a helper inside an app bundle can start the app")
    func appBundle() {
        #expect(MCPHelperRelay.appBundle(containing: "/Applications/MacViewer.app/Contents/MacOS/macviewer-mcp")
            == "/Applications/MacViewer.app")
        #expect(MCPHelperRelay.appBundle(containing: "/tmp/build/debug/macviewer-mcp") == nil)
    }
}
