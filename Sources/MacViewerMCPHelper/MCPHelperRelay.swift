import Darwin
import Foundation
import MacViewerMCPShared

/// The logic of `macviewer-mcp`, the stdio MCP server that AI apps launch.
///
/// AI apps start every configured MCP server when a session begins, so the
/// helper must not open MacViewer then. While the app's socket is not reachable
/// it answers `initialize`, `tools/list`, `ping` and errors itself from
/// `MCPServer` (the same code the app uses). Only a `tools/call` starts
/// MacViewer; the helper then waits for the socket, replays the client's
/// `initialize` so the app knows who is calling, and relays the call. Once
/// connected, every line is relayed unchanged.
///
/// `handle` must be called from one thread at a time, in input order. Output
/// may come from that thread or from the socket reader, so `write` must be
/// thread-safe.
public final class MCPHelperRelay: @unchecked Sendable {
    public struct Environment: Sendable {
        /// Returns a connected socket to MacViewer, or nil when it is not listening.
        public var connect: @Sendable () -> Int32?
        /// Starts MacViewer in the background. Returns false when there is no app to start.
        public var launchApp: @Sendable () -> Bool
        /// Writes one line to the client (without a newline).
        public var write: @Sendable (String) -> Void
        /// How long a `tools/call` waits for the socket after starting the app.
        public var launchTimeout: TimeInterval = 10
        public var pollInterval: TimeInterval = 0.25
        /// After a start that never produced a socket (e.g. agents are turned off),
        /// later calls in this window fail at once instead of waiting again.
        public var launchRetryDelay: TimeInterval = 30

        public init(connect: @escaping @Sendable () -> Int32?, launchApp: @escaping @Sendable () -> Bool,
                    write: @escaping @Sendable (String) -> Void) {
            self.connect = connect
            self.launchApp = launchApp
            self.write = write
        }
    }

    public static let replayID = "macviewer-helper-initialize"
    public static let unavailableMessage = "MacViewer is not running, or AI agents are turned off. Open MacViewer › Settings › AI Agents and turn on “Allow AI agents to use MacViewer”."

    private let environment: Environment
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var initializeLine: String?
    /// Only touched by `handle`, which runs on one thread.
    private var lastFailedLaunch: Date?

    public init(environment: Environment) { self.environment = environment }

    /// Connects if MacViewer is already listening. Never starts the app.
    public func start() {
        guard let fd = environment.connect() else { return }
        lock.lock(); attach(fd); lock.unlock()
    }

    public func handle(_ line: String) {
        let message = try? JSONValue.parse(line)
        let method = message?["method"]?.stringValue
        if method == "initialize" { lock.lock(); initializeLine = line; lock.unlock() }
        if relay(line, method: method) { return }
        switch MCPServer.route(message) {
        case .ignore:
            return
        case let .reply(text):
            environment.write(text)
        case let .callTool(id, _, _):
            if launchAndRelay(line, method: method) { return }
            environment.write(MCPServer.errorResponse(id: id, code: -32000, message: Self.unavailableMessage))
        }
    }

    /// Starts MacViewer and relays `line` once its socket appears.
    private func launchAndRelay(_ line: String, method: String?) -> Bool {
        if let failed = lastFailedLaunch, Date().timeIntervalSince(failed) < environment.launchRetryDelay { return false }
        guard environment.launchApp() else { return false }
        let deadline = Date().addingTimeInterval(environment.launchTimeout)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: environment.pollInterval)
            if relay(line, method: method) { lastFailedLaunch = nil; return true }
        }
        lastFailedLaunch = Date()
        return false
    }

    /// Sends `line` to MacViewer if it is reachable now, connecting if needed.
    private func relay(_ line: String, method: String?) -> Bool {
        lock.lock()
        var fd = socketFD
        if fd < 0, let connected = environment.connect() {
            attach(connected)
            fd = connected
            // The client initialized before this connection existed; replay the
            // handshake so MacViewer knows the client's name. Its reply is dropped.
            if method != "initialize", let initialize = initializeLine,
               let object = try? JSONValue.parse(initialize) {
                _ = Self.send(fd, object.setting("id", to: .string(Self.replayID)).compactText)
            }
        }
        lock.unlock()
        guard fd >= 0 else { return false }
        if Self.send(fd, line) { return true }
        // MacViewer went away. Forget the socket and wake its reader, which closes it.
        lock.lock()
        if socketFD == fd { socketFD = -1; shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        return false
    }

    /// Adopts a socket and starts relaying its output. Call with `lock` held.
    private func attach(_ fd: Int32) {
        socketFD = fd
        Thread { [weak self] in self?.readSocket(fd) }.start()
    }

    private func readSocket(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0a) {
                let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...newline)
                // Drop the reply to an initialize this helper replayed itself.
                if line.contains(Self.replayID), (try? JSONValue.parse(line))?["id"] == .string(Self.replayID) { continue }
                environment.write(line)
            }
        }
        lock.lock()
        if socketFD == fd { socketFD = -1 }
        lock.unlock()
        close(fd)
    }

    private static func send(_ fd: Int32, _ line: String) -> Bool {
        var data = Data(line.utf8)
        data.append(0x0a)
        return data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 { offset += written } else if errno != EINTR { return false }
            }
            return true
        }
    }
}

// MARK: - The real environment

extension MCPHelperRelay.Environment {
    /// MacViewer's socket, the app bundle around `executablePath`, and stdout.
    public static func live(executablePath: String) -> Self {
        Self(connect: { MCPHelperRelay.connectSocket(path: MCPSocketLocation.path) },
             launchApp: { MCPHelperRelay.launchApp(containing: executablePath) },
             write: MCPHelperRelay.writeStandardOutput)
    }
}

extension MCPHelperRelay {
    public static func connectSocket(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// The `.app` bundle that contains `executablePath`, or nil outside a bundle.
    public static func appBundle(containing executablePath: String) -> String? {
        let executable = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path
        guard let range = executable.range(of: ".app/Contents/MacOS/") else { return nil }
        return String(executable[..<range.lowerBound]) + ".app"
    }

    /// Opens MacViewer in the background if the helper lives inside its bundle.
    public static func launchApp(containing executablePath: String) -> Bool {
        guard let app = appBundle(containing: executablePath) else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", app]
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static let outputLock = NSLock()

    @Sendable public static func writeStandardOutput(_ line: String) {
        outputLock.lock(); defer { outputLock.unlock() }
        var data = Data(line.utf8)
        data.append(0x0a)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(STDOUT_FILENO, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 { offset += written } else if errno != EINTR { exit(0) }
            }
        }
    }
}
