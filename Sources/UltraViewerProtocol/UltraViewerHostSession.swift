import Foundation

/// A separate native host registration and relay. Capture and system input are
/// owned by the app, after password verification and explicit local approval.
///
/// Frame pacing is acknowledgment-driven: at most one frame is in flight, so a
/// slow relay link or a slow Windows viewer naturally throttles capture and the
/// session stays link-limited instead of queueing stale frames. `HostCapturePacing`
/// only shapes the small delay before the next capture, not a fixed frame rate.
public actor UltraViewerHostSession {
    public struct Configuration: Sendable {
        public var registration: ClientRegistration.Request
        public var commandHost: String
        public var listenerPort: UInt16
        public var keepaliveInterval: TimeInterval = RelayKeepalive.hostInterval
        public init(registration: ClientRegistration.Request,
                    commandHost: String = "functions3.ultraviewer.net", listenerPort: UInt16 = 443) {
            self.registration = registration; self.commandHost = commandHost; self.listenerPort = listenerPort
        }
    }
    public struct IncomingRequest: Identifiable, Sendable, Equatable {
        public let id: UUID
        /// The peer's claim, not an independently verified account identity.
        public let viewerID: String
        public let displayName: String?
        /// The viewer proved the master password rather than the random one.
        public let usedMasterPassword: Bool
    }
    /// A local confirmation token. Credentials stay inside the session until
    /// this exact request has been approved and its acknowledgment was sent.
    public struct SideSwitchApproval: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let sessionID: UUID
        public let claimedID: String
    }
    public enum Event: Sendable {
        case status(String), registered(String), request(IncomingRequest), connected(IncomingRequest)
        case captureRequested(UUID), input(session: UUID, payload: Data), releaseInput, viewerEnded(String?)
        case chat(session: UUID, text: String), typing(session: UUID, active: Bool)
        case clipboard(session: UUID, text: String)
        case fileOffer(session: UUID, offer: FileTransferOffer)
        case fileProgress(session: UUID, transferID: String, bytes: Int64)
        case fileCompleted(session: UUID, transferID: String)
        case fileCanceled(session: UUID, transferID: String)
        case fileFailed(session: UUID, transferID: String, reason: String)
        case sideSwitchRequested(session: UUID, request: SideSwitchApproval)
    }
    public struct Diagnostics: Encodable, Sendable {
        public var registered = false
        public var systemCommands: [String] = []
        public var relayOpened = false
        public var relayAddressReceived = false
        public var relayAvailabilitySent = false
        public var loginAttempts = 0
        public var passwordVerified = false
        public var initializationSent = false
        public var viewerInitialized = false
        public var framesSent = 0
        public var frameAcknowledgments = 0
        public var inputMessages = 0
        public var rejectedSources = 0
        public var commandKeepalives = 0
        public var relayPongs = 0
        public var forwardedMessages = 0
        public var forwardedFormatFlags = 0
        public var peerCommands: [String] = []
        public var lastRelayError: String?
        public var chatMessagesSent = 0
        public var chatMessagesReceived = 0
        public var clipboardMessagesSent = 0
        public var clipboardMessagesReceived = 0
        /// Realtime events dropped because the UI consumer fell behind.
        public var droppedRealtimeEvents = 0
        public var droppedInputEvents = 0
        /// Viewer quality preset last received on the `31|||N` command; nil
        /// until a viewer actually sends one.
        public var qualityLevel: Int?
        /// Partial-region vs full-canvas frames actually sent.
        public var partialFramesSent = 0
        public var fullFramesSent = 0
        /// Percentage of the canvas covered by the last sent region (100 = full).
        public var lastRegionCoveragePercent = 0.0
        /// Encoded multipart bytes of the last sent frame.
        public var lastFrameBytes = 0
        /// Captures discarded because a previous frame was still encoding.
        public var droppedFramesWhileEncoding = 0
    }
    public enum Failure: Swift.Error, LocalizedError {
        case alreadyRunning, notConnected, relayUnavailable, timedOut, slowConsumer, unsupportedDisplay
        /// Command 60: complete UltraViewer's security check, then start again.
        case verificationRequired(UltraViewerVerification.Challenge)
        public var errorDescription: String? {
            switch self {
            case .alreadyRunning: "Incoming access is already running."
            case .notConnected: "The incoming connection is no longer available."
            case .relayUnavailable: "The UltraViewer incoming relay is unavailable. Try again."
            case .timedOut: "The incoming UltraViewer connection timed out."
            case .slowConsumer: "The incoming session could not process its updates."
            case .unsupportedDisplay: "The Windows viewer requested an unsupported screen color mode. Use 16-bit color."
            case .verificationRequired: UltraViewerVerification.message
            }
        }
    }
    private struct Route: Equatable, Sendable {
        let address: RelayIPv4Address
        let port: UInt16
    }
    private struct Peer: Sendable {
        var request: IncomingRequest
        var login: HostLoginRequest
        var route: Route
    }
    private enum PeerPhase { case none, approval, starting, streaming }
    private var running = false
    private var generation = UUID()
    private var relayGeneration = UUID()
    private var configuration: Configuration?
    private var defaultRelayAddresses = ""
    private var defaultRelayHostnames = ""
    private var command: FramedTCPTransport?
    private var relay: FramedTCPTransport?
    private var relayRequest: HostRelayMessages.RelayRequest?
    private var relayAddress: HostRelayMessages.RelayAddress?
    private var commandTask: Task<Void, Never>?
    private var relayTask: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var commandLink = CommandLinkWatch()
    private var registrationDeadline: Task<Void, Never>?
    private var relayDeadline: Task<Void, Never>?
    private var viewerDeadline: Task<Void, Never>?
    private var viewerDeadlineID = UUID()
    private var initializationID = UUID()
    private var controlRevision = UUID()
    private var captureTimer: Task<Void, Never>?
    private var events: AsyncThrowingStream<Event, any Swift.Error>.Continuation?
    private var peer: Peer?
    private var peerPhase = PeerPhase.none
    private var sessionToolsGate = HostedSessionToolsGate()
    private var controlAllowed = false
    private var clipboardAllowed = false
    private var files = FileTransferEngine()
    private var fileOutbox: [FileTransferMessage] = []
    private var fileSending = false
    private var fileSendRevision = UUID()
    private var sideSwitch = HostSideSwitchApprovalGate()
    private var loginThrottle = HostLoginThrottle()
    private var pendingFrame: HostedScreenFrame?
    private var lastFrame: HostedScreenFrame?
    private var nextSequence = HostedScreenMessage.firstFrameNumber
    private let pacing = HostCapturePacing.standard
    private let frameEncoder = HostedFrameEncoder()
    /// One frame at a time is encoded and written, so frames keep their order.
    /// The next capture starts only after that.
    private var sendingFrame = false
    private var frameWindow = HostFrameWindow()
    private var lastCaptureRequest: UInt64 = 0
    private var captureDue: UInt64?
    private var lastInput: UInt64?
    private var lastViewerActivity: UInt64 = 0
    private var captureTicket: UUID?
    /// One coalesced pointer move waiting for the next delivery slot. A burst
    /// of Windows mouse moves keeps only the newest position.
    private var pendingPointerMove: (session: UUID, payload: Data)?
    private var pointerMoveFlushTask: Task<Void, Never>?
    private var droppedInputTracker = HostDroppedInputTracker()
    public private(set) var diagnostics = Diagnostics()

    public init() {}

    public func start(configuration: Configuration) throws -> AsyncThrowingStream<Event, any Swift.Error> {
        guard !running else { throw Failure.alreadyRunning }
        _ = try configuration.registration.encode()
        guard !configuration.registration.usesProxy else { throw Failure.relayUnavailable }
        self.configuration = configuration
        diagnostics = Diagnostics(); running = true
        commandLink = CommandLinkWatch()
        sendingFrame = false
        let token = UUID(); generation = token
        // The host UI consumer can stall (permission prompt, modal file panel,
        // hot-plug). Realtime events are dropped under that pressure, so the
        // buffer only has to absorb bursts of state events.
        let pair = AsyncThrowingStream<Event, any Swift.Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        events = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.stop(ifGeneration: token) } }
        commandTask = Task { [weak self] in await self?.openCommand(token) }
        return pair.stream
    }

    public func approve(_ id: UUID, firstFrame: HostedScreenFrame, allowsControl: Bool) async throws {
        guard peerPhase == .approval, peer?.request.id == id, let peer else { throw Failure.notConnected }
        try await initialize(peer, frame: firstFrame, control: allowsControl,
                             resetSequence: HostFrameNumberPolicy.resetsSequence(for: .freshApproval))
    }

    public func decline(_ id: UUID) async {
        guard peer?.request.id == id else { return }
        await endViewer(reason: "The incoming request was declined.")
    }

    public func setControlAllowed(_ allowed: Bool, session: UUID? = nil) async throws {
        guard peerPhase == .starting || peerPhase == .streaming, let peer else { throw Failure.notConnected }
        if let session, session != peer.request.id { return }
        controlAllowed = allowed
        controlRevision = UUID()
        if !allowed { try emit(.releaseInput) }
        try await sendControlPermission(session: peer.request.id)
    }

    public func isControlAllowed(for session: UUID) -> Bool {
        running && peerPhase == .streaming && peer?.request.id == session && controlAllowed
    }

    public func submitFrame(_ frame: HostedScreenFrame, ticket: UUID) async throws {
        guard peerPhase == .streaming, captureTicket == ticket else { return }
        captureTicket = nil
        guard !sendingFrame else {
            // The previous frame is still being sent and schedules the next
            // capture when it is done.
            diagnostics.droppedFramesWhileEncoding += 1
            return
        }
        if let previous = lastFrame, previous.hasSameLayout(as: frame),
           previous.rgb555BottomUp == frame.rgb555BottomUp {
            scheduleCapture(after: unchangedDelay())
            return
        }
        try await sendFrame(frame)
    }

    public func endViewer() async { await endViewer(reason: "You ended the incoming session.") }
    public func endViewer(session: UUID) async {
        guard peer?.request.id == session else { return }
        await endViewer(reason: "The Mac screen is no longer available.")
    }
    /// Ends any connected viewer first so it is told the session is over.
    public func stop() async {
        if running, peer != nil { await endViewer() }
        await finish(nil)
    }

    public func sendChat(_ text: String, session: UUID) async throws {
        guard canUseSessionTools(session), let peer else { throw Failure.notConnected }
        try await send(ChatProtocol.hostToViewer(text: text), route: peer.route)
        diagnostics.chatMessagesSent += 1
    }

    public func sendTyping(_ typing: Bool, session: UUID) async throws {
        guard canUseSessionTools(session), let peer else { throw Failure.notConnected }
        try await send(ChatProtocol.hostToViewerTyping(typing), route: peer.route)
    }

    public func setClipboardSharing(_ enabled: Bool, session: UUID) throws {
        guard canUseSessionTools(session) else { throw Failure.notConnected }
        clipboardAllowed = enabled
    }

    public func sendClipboard(_ text: String, session: UUID) async throws {
        guard canUseSessionTools(session), clipboardAllowed, let peer else { throw Failure.notConnected }
        try await send(ClipboardProtocol.hostToViewer(text), route: peer.route)
        diagnostics.clipboardMessagesSent += 1
    }

    /// File transfer is scoped to the currently approved viewing session.
    public func sendFile(_ url: URL, session: UUID) async throws -> FileTransferOffer {
        guard canUseSessionTools(session) else { throw Failure.notConnected }
        let (offer, update) = try files.offerFile(url)
        do { try await applyFileUpdate(update, session: session) }
        catch { _ = files.cancel(offer.transferID); throw error }
        return offer
    }

    public func acceptFile(_ transferID: String, to destination: URL, session: UUID) async throws {
        guard canUseSessionTools(session) else { throw Failure.notConnected }
        let update = try files.accept(transferID, to: destination)
        do { try await applyFileUpdate(update, session: session) }
        catch { _ = files.cancel(transferID); throw error }
    }

    public func cancelFile(_ transferID: String, session: UUID) async throws {
        guard canUseSessionTools(session) else { throw Failure.notConnected }
        try await applyFileUpdate(files.cancel(transferID), session: session)
    }

    private func canUseSessionTools(_ session: UUID) -> Bool {
        (peerPhase == .starting || peerPhase == .streaming)
            && peer?.request.id == session && sessionToolsGate.permits(session)
    }

    private func applyFileUpdate(_ update: FileTransferEngine.Update, session: UUID) async throws {
        guard canUseSessionTools(session) else { throw Failure.notConnected }
        for event in update.events {
            switch event {
            case let .offer(offer): try emit(.fileOffer(session: session, offer: offer))
            case let .progress(id, bytes): try emit(.fileProgress(session: session, transferID: id, bytes: bytes))
            case let .completed(id): try emit(.fileCompleted(session: session, transferID: id))
            case let .canceled(id):
                fileOutbox.removeAll { $0.transferID == id }
                try emit(.fileCanceled(session: session, transferID: id))
            case let .failed(id, reason):
                fileOutbox.removeAll { $0.transferID == id }
                try emit(.fileFailed(session: session, transferID: id, reason: reason))
            }
        }
        fileOutbox.append(contentsOf: update.messages)
        guard !fileSending else { return }
        fileSending = true
        let revision = fileSendRevision
        defer { if fileSendRevision == revision { fileSending = false } }
        while canUseSessionTools(session), fileSendRevision == revision,
              let route = peer?.route, !fileOutbox.isEmpty {
            let encoded = try fileOutbox.removeFirst().encode(for: .host)
            try await send(encoded.payload, route: route)
        }
    }

    /// Only the current, locally approved viewer can switch roles. A successful
    /// return authorizes the caller to start its explicitly approved connection;
    /// the caller then ends this UUID-scoped incoming viewer, not registration.
    public func approveSideSwitch(_ approval: UUID, session: UUID) async throws
        -> RemoteControlCommands.SideSwitchRequest {
        guard running, peerPhase == .streaming, let peer, peer.request.id == session,
              let request = sideSwitch.beginApproval(approval, session: session) else {
            throw Failure.notConnected
        }
        let token = generation
        defer { sideSwitch.completeApproval(approval) }
        try await send(RemoteControlCommands.sideSwitchAcknowledgment(), route: peer.route)
        // Windows may close its viewer immediately after receiving54. That
        // expected close must not cancel an already approved reverse connection.
        // A replacement viewer or a restarted host still invalidates it.
        guard running, generation == token,
              self.peer == nil || (self.peer?.request.id == session && self.peer?.route == peer.route) else {
            throw Failure.notConnected
        }
        return request
    }

    public func declineSideSwitch(_ approval: UUID, session: UUID) {
        sideSwitch.decline(approval, session: session)
    }

    private func stop(ifGeneration token: UUID) async {
        guard generation == token else { return }
        await finish(nil)
    }

    private func openCommand(_ token: UUID) async {
        guard running, generation == token, let config = configuration else { return }
        do {
            try emit(.status("Getting this Mac’s UltraViewer ID…"))
            let opened = try await RelayCommandConnection.openRegistered(host: config.commandHost,
                port: config.listenerPort,
                security: .tls(serverName: "ultraviewer", certificateName: "functions3.ultraviewer.net"),
                initialRequest: RelayHTTPPreamble.request(host: "functions3.ultraviewer.net"),
                registration: try config.registration.relayEnvelope(cipher: .desktopServerCommands))
            let transport = opened.transport, stream = opened.stream
            guard running, generation == token else { await transport.close(); return }
            command = transport
            registrationDeadline = Task { [weak self] in
                do { try await Task.sleep(seconds: 20); await self?.registrationExpired(token) } catch {}
            }
            if case let .system(payload) = try RelayEnvelope.decode(opened.firstFrame) {
                try await consumeCommand(payload, token: token)
            }
            for try await bytes in stream {
                guard running, generation == token else { return }
                commandLink.received()
                if case let .system(payload) = try RelayEnvelope.decode(bytes) {
                    try await consumeCommand(payload, token: token)
                }
            }
            if generation == token { await finish(Failure.relayUnavailable) }
        } catch { if generation == token { await finish(error) } }
    }

    private func consumeCommand(_ payload: Data, token: UUID) async throws {
        let tag = Self.systemTag(payload)
        if diagnostics.systemCommands.count < 128 { diagnostics.systemCommands.append(tag) }
        if !diagnostics.registered, let challenge = UltraViewerVerification.Challenge(command: payload) {
            throw Failure.verificationRequired(challenge)
        }
        if tag == "3", !diagnostics.registered {
            let reply = try ClientRegistration.Reply.parse(payload)
            defaultRelayAddresses = reply.pingList
            defaultRelayHostnames = reply.pingHostNameList
            diagnostics.registered = true; registrationDeadline?.cancel(); registrationDeadline = nil
            try emit(.registered(reply.assignedIDText))
            let interval = configuration?.keepaliveInterval ?? RelayKeepalive.hostInterval
            heartbeat = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(seconds: interval) } catch { return }
                    // Not awaited: a send can hang on a dead network, and the
                    // next beat must still run to notice that.
                    Task { [weak self] in await self?.keepalive(token) }
                }
            }
        } else if (tag == "11" || tag == "17"), diagnostics.registered {
            try emit(.status("Preparing the incoming Windows connection…"))
            let request = try HostRelayMessages.request(payload, defaultAddresses: defaultRelayAddresses,
                                                        defaultHostnames: defaultRelayHostnames)
            if relayRequest == request, relayAddress != nil {
                try await advertiseRelay()
            } else if peer == nil {
                relayTask?.cancel()
                let old = relay; relay = nil
                relayAddress = nil; relayRequest = request
                let relayToken = UUID(); relayGeneration = relayToken
                await old?.close()
                guard running, generation == token, relayGeneration == relayToken else { return }
                relayTask = Task { [weak self] in await self?.openRelay(request, token: token, relayToken: relayToken) }
            }
        }
    }

    private func openRelay(_ request: HostRelayMessages.RelayRequest, token: UUID, relayToken: UUID) async {
        guard running, generation == token, relayGeneration == relayToken, let config = configuration else { return }
        let transport = FramedTCPTransport(); relay = transport
        do {
            let stream = try await transport.open(host: request.address.description, port: config.listenerPort,
                security: .tls(serverName: "ultraviewer", certificateName: request.hostname),
                initialRequest: RelayHTTPPreamble.request(host: request.hostname), expectsHTTPResponse: true)
            guard generation == token, relayGeneration == relayToken else { await transport.close(); return }
            diagnostics.relayOpened = true
            relayDeadline?.cancel()
            relayDeadline = Task { [weak self] in
                do {
                    try await Task.sleep(seconds: 15)
                    await self?.relayAddressExpired(token: token, relayToken: relayToken)
                } catch {}
            }
            try await transport.send(HostRelayMessages.addressRequestEnvelope)
            for try await bytes in stream {
                guard running, generation == token, relayGeneration == relayToken else { return }
                let envelope = try RelayEnvelope.decode(bytes)
                switch envelope {
                case let .system(payload):
                    if payload == Data("pong".utf8) { diagnostics.relayPongs += 1 }
                    else if payload.starts(with: Data("0:".utf8)) {
                        relayAddress = try HostRelayMessages.address(payload)
                        relayDeadline?.cancel(); relayDeadline = nil
                        diagnostics.relayAddressReceived = true
                        try await advertiseRelay()
                    }
                case let .forward(address, port, flag, payload):
                    diagnostics.forwardedMessages += 1
                    if flag { diagnostics.forwardedFormatFlags += 1 }
                    guard let decoded = try? HostRelayMessages.peerPayload(payload, unicode: flag) else {
                        if diagnostics.peerCommands.count < 64 { diagnostics.peerCommands.append("unsupported-text") }
                        continue
                    }
                    if diagnostics.peerCommands.count < 64 {
                        diagnostics.peerCommands.append(decoded.starts(with: Data("login:".utf8)) ? "login" : Self.peerTag(decoded))
                    }
                    try await consumePeer(decoded, route: Route(address: address, port: port), token: token)
                }
            }
            if generation == token, relayGeneration == relayToken { await relayEnded() }
        } catch {
            if generation == token, relayGeneration == relayToken {
                await relayEnded(reason: error.localizedDescription)
            }
        }
    }

    private func advertiseRelay() async throws {
        guard let request = relayRequest, let address = relayAddress else { return }
        try await sendCommand(HostRelayMessages.availability(request: request, publicAddress: address))
        diagnostics.relayAvailabilitySent = true
        try emit(.status("Waiting for the Windows computer’s login…"))
    }

    private func consumePeer(_ payload: Data, route: Route, token: UUID) async throws {
        if payload.starts(with: Data("login:".utf8)) {
            diagnostics.loginAttempts += 1
            let now = Date()
            let login = loginThrottle.isLocked(at: now) ? nil : try? HostLoginRequest.decode(payload)
            let registration = configuration?.registration
            let usedRandomPassword = registration.map { (try? login?.verify(randomPassword: $0.password)) == true } ?? false
            // The master password is checked only when the random one fails, as on Windows.
            let usedMasterPassword = !usedRandomPassword
                && registration.map { login?.verify(customPasswordProof: $0.customPassword) == true } ?? false
            guard let login, usedRandomPassword || usedMasterPassword else {
                let startsLockout = loginThrottle.recordFailure(at: now)
                try await send(try MultipartPayload.encode([Data([22])]), route: route)
                if startsLockout {
                    try emit(.status("Too many wrong passwords. New connections are refused for 5 minutes."))
                }
                return
            }
            loginThrottle.recordSuccess()
            diagnostics.passwordVerified = true
            guard login.displayColors == 2, Self.supportedVersion(login.clientVersion),
                  !login.connectionHashKey.isEmpty, login.connectionHashKey.utf8.count <= 128 else {
                try await send(try MultipartPayload.encode([Data([27])]), route: route)
                try emit(.status("The Windows viewer needs modern 16-bit screen mode."))
                return
            }
            if let old = peer {
                if old.route == route, old.login.connectionHashKey == login.connectionHashKey,
                   peerPhase == .streaming, let frame = lastFrame {
                    var renewed = old; renewed.login = login
                    // The viewer re-logged in and starts a fresh renderer, so it
                    // expects frame numbers from the beginning again.
                    try await initialize(renewed, frame: frame, control: controlAllowed,
                                         resetSequence: HostFrameNumberPolicy.resetsSequence(for: .viewerRelogin))
                } else if old.route != route {
                    try await send(try MultipartPayload.encode([Data([27])]), route: route)
                }
                return
            }
            let name = String(login.displayName.prefix(50))
            let request = IncomingRequest(id: UUID(), viewerID: login.claimedID,
                                          displayName: name.isEmpty ? nil : name,
                                          usedMasterPassword: usedMasterPassword)
            peer = Peer(request: request, login: login, route: route)
            peerPhase = .approval
            try emit(.request(request))
            armViewerDeadline(token: token, request: request.id, seconds: 45)
            return
        }
        guard let peer, peer.route == route else { diagnostics.rejectedSources += 1; return }
        lastViewerActivity = DispatchTime.now().uptimeNanoseconds
        if canUseSessionTools(peer.request.id), let message = FileTransferMessage.decodeViewerPayload(payload) {
            try await applyFileUpdate(files.consume(message), session: peer.request.id)
            return
        }
        if payload.starts(with: Data("54|||".utf8)) {
            guard let request = try? RemoteControlCommands.decodeSideSwitchRequest(payload),
                  let approval = sideSwitch.receive(request, session: peer.request.id,
                    approvedViewerID: peer.request.viewerID, isSharing: peerPhase == .streaming) else { return }
            try emit(.sideSwitchRequested(session: peer.request.id, request: approval))
            return
        }
        if canUseSessionTools(peer.request.id),
           payload.starts(with: Data("33|||".utf8)) || payload.starts(with: Data("5|||".utf8)) {
            guard clipboardAllowed,
                  let text = try? ClipboardProtocol.decodeNormalizedViewerToHost(payload) else { return }
            diagnostics.clipboardMessagesReceived += 1
            try emit(.clipboard(session: peer.request.id, text: text))
            return
        }
        if canUseSessionTools(peer.request.id), let event = try? ChatProtocol.decodeHostPayload(payload) {
            switch event {
            case let .message(text):
                diagnostics.chatMessagesReceived += 1
                try emit(.chat(session: peer.request.id, text: text))
            case let .typing(typing): try emit(.typing(session: peer.request.id, active: typing))
            }
            return
        }
        if payload == Data("17".utf8), peerPhase == .starting {
            cancelViewerDeadline()
            diagnostics.viewerInitialized = true
            peerPhase = .streaming
            sessionToolsGate.didConnect(peer.request.id)
            try emit(.connected(peer.request))
            if let frame = pendingFrame, !sendingFrame {
                // A frame still being sent owns the pipeline and sends the
                // pending frame when it finishes.
                pendingFrame = nil
                try await sendFrame(frame)
            }
            return
        }
        let tag = Self.peerTag(payload)
        if tag == "19" { await endViewer(reason: "The Windows computer disconnected."); return }
        if tag == "20" {
            try await send(HostedScreenMessage.keepaliveReply(), route: route)
        } else if tag == "18", peerPhase == .streaming, frameWindow.acknowledged() {
            diagnostics.frameAcknowledgments += 1
            if frameWindow.isEmpty {
                armIdleViewerDeadline(token: generation, request: peer.request.id)
            } else {
                armViewerDeadline(token: generation, request: peer.request.id,
                                  seconds: HostViewerDeadline.seconds(forFrameBytes: frameWindow.bytes))
            }
            // The acknowledgment is the backpressure: it makes room for the next
            // frame. A capture that is already scheduled keeps its time.
            if captureDue == nil { scheduleCapture(after: changedDelay()) }
        } else if tag == "31", let quality = HostQualityPolicy.parse(payload) {
            // The canvas is always lossless RGB555, so there is no quality to
            // trade for speed. Never slow the capture down for a preset:
            // "Prefer speed" used to cap the screen at five frames a second.
            diagnostics.qualityLevel = quality
        } else if tag == "32", payload == Data("32|||2".utf8) {
            // Supported RGB555 converter mode: already the host's only mode.
        } else if tag == "32", payload == Data("32|||1".utf8) {
            await endViewer(reason: Failure.unsupportedDisplay.localizedDescription)
        } else if peerPhase == .streaming, controlAllowed,
                  (payload.starts(with: Data("8|||".utf8)) || payload.starts(with: Data([30, 124, 124, 124]))) {
            guard payload.count <= 4096 else { return }
            diagnostics.inputMessages += 1
            try deliverInput(session: peer.request.id, payload: payload)
            captureSoonAfterInput()
        }
    }

    /// Sends a fresh screen initialization. A new viewer session restarts the
    /// frame numbering; a display change during an existing stream keeps it,
    /// because the viewer's renderer still expects the previously sent number
    /// plus one (our own decoder enforces exactly that rule).
    private func initialize(_ approved: Peer, frame: HostedScreenFrame, control: Bool,
                            resetSequence: Bool) async throws {
        let token = generation
        let revision = UUID(); initializationID = revision
        let initialization = try HostedScreenMessage.initialization(width: frame.width, height: frame.height,
                                                                     version: "6.6.133", monitors: frame.monitors)
        peer = approved; peerPhase = .starting; controlAllowed = control
        sideSwitch.reset()
        controlRevision = UUID()
        pendingFrame = frame; lastFrame = nil
        if resetSequence { nextSequence = HostedScreenMessage.firstFrameNumber }
        frameWindow.reset(); captureTicket = nil; cancelCaptureTimer()
        try emit(.releaseInput)
        armViewerDeadline(token: token, request: approved.request.id, seconds: 20)
        try await send(initialization, route: approved.route)
        guard running, generation == token, initializationID == revision,
              peer?.request.id == approved.request.id else { return }
        diagnostics.initializationSent = true
        try await sendControlPermission(session: approved.request.id)
    }

    private func sendControlPermission(session: UUID) async throws {
        while running, peer?.request.id == session {
            guard let route = peer?.route else { return }
            let revision = controlRevision
            let flag: UInt8 = controlAllowed ? 0 : 1
            try await send(try MultipartPayload.encode([Data([49]), Data([flag])]), route: route)
            if controlRevision == revision { return }
        }
    }

    private func sendFrame(_ frame: HostedScreenFrame) async throws {
        guard peerPhase == .streaming, frameWindow.hasRoom, !sendingFrame, let currentPeer = peer else { return }
        if let old = lastFrame, !old.hasSameLayout(as: frame) {
            try await initialize(currentPeer, frame: frame, control: controlAllowed,
                                 resetSequence: HostFrameNumberPolicy.resetsSequence(for: .displayLayoutChange))
            return
        }
        // The first frame after initialization is always a full canvas; later
        // frames may send only the dirty rectangle.
        let region: HostedScreenRegion
        if let previous = lastFrame {
            guard let changed = HostedScreenFrameDiff.changedRegion(
                previous: previous, current: frame,
                // The dirty rectangle is a crop of the canvas, so it is never
                // more bytes than the full frame.
                fullFrameThreshold: 1) else {
                // Pixels became identical between the fast path and here; keep
                // the capture loop alive without sending anything.
                scheduleCapture(after: unchangedDelay())
                return
            }
            region = changed
        } else {
            region = .full(width: frame.width, height: frame.height)
        }
        guard nextSequence < Int32.max else { throw Failure.unsupportedDisplay }
        let sequence = nextSequence
        let peerID = currentPeer.request.id
        let route = currentPeer.route
        let token = generation
        let initializationToken = initializationID
        // Row reversal + Zstd run on the encoder actor, not on the session actor.
        sendingFrame = true
        let data: Data
        do {
            data = try await frameEncoder.encode(frame, region: region, sequence: sequence)
        } catch {
            if generation == token { sendingFrame = false }
            throw error
        }
        // The viewer may have re-initialized, reconnected or departed while the
        // frame encoded. Drop the encoded bytes rather than committing a stale
        // sequence or ack state to the new initialization.
        guard running, generation == token else { return }
        guard peerPhase == .streaming, peer?.request.id == peerID,
              initializationID == initializationToken else {
            sendingFrame = false
            try await sendPendingFrame()
            return
        }
        nextSequence += 1; frameWindow.sent(bytes: data.count); lastFrame = frame
        diagnostics.framesSent += 1
        if region.isFull {
            diagnostics.fullFramesSent += 1
        } else {
            diagnostics.partialFramesSent += 1
        }
        let canvasPixels = max(1, frame.width * frame.height)
        diagnostics.lastRegionCoveragePercent = Double(region.area) * 100 / Double(canvasPixels)
        diagnostics.lastFrameBytes = data.count
        // A multi-megabyte frame needs more than the base deadline on a slow but
        // progressing uplink; never disconnect mid-frame.
        armViewerDeadline(token: token, request: peerID,
                          seconds: HostViewerDeadline.seconds(forFrameBytes: frameWindow.bytes))
        do {
            try await send(data, route: route)
        } catch {
            if generation == token { sendingFrame = false }
            throw error
        }
        guard running, generation == token else { return }
        sendingFrame = false
        if pendingFrame != nil {
            try await sendPendingFrame()
        } else {
            scheduleCapture(after: changedDelay())
        }
    }

    /// The first frame of a new initialization that arrived while another
    /// frame was still being encoded or written.
    private func sendPendingFrame() async throws {
        guard peerPhase == .streaming, let pending = pendingFrame else { return }
        pendingFrame = nil
        try await sendFrame(pending)
    }

    /// Captures start at most once per `changedFrameDelay`; the time spent
    /// capturing, encoding and sending counts towards it.
    private func changedDelay() -> TimeInterval {
        pacing.delay(sinceLastCapture: Self.seconds(since: lastCaptureRequest))
    }

    /// A still screen is checked slowly, except just after input: the result of
    /// a click or key must not wait for the idle interval.
    private func unchangedDelay() -> TimeInterval {
        pacing.unchangedDelay(sinceLastInput: lastInput.map(Self.seconds(since:)))
    }

    private static func seconds(since nanoseconds: UInt64) -> TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        return now > nanoseconds ? TimeInterval(now - nanoseconds) / 1_000_000_000 : 0
    }

    /// Brings an idle check forward. A capture that is due sooner keeps its
    /// time, so a stream of pointer moves cannot postpone it.
    private func captureSoonAfterInput() {
        let now = DispatchTime.now().uptimeNanoseconds
        lastInput = now
        guard let captureDue, captureDue > now + UInt64(pacing.inputDelay * 1_000_000_000) else { return }
        scheduleCapture(after: pacing.inputDelay)
    }

    private func cancelCaptureTimer() {
        captureTimer?.cancel(); captureTimer = nil; captureDue = nil
    }

    private func scheduleCapture(after delay: TimeInterval) {
        guard peerPhase == .streaming, frameWindow.hasRoom, !sendingFrame, captureTicket == nil,
              let id = peer?.request.id else { return }
        captureTimer?.cancel()
        captureDue = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, delay) * 1_000_000_000)
        let token = generation
        captureTimer = Task { [weak self] in
            do { try await Task.sleep(seconds: delay); await self?.requestCapture(token: token, session: id) } catch {}
        }
    }

    private func requestCapture(token: UUID, session: UUID) {
        // A replaced timer may already be past its sleep.
        guard !Task.isCancelled, running, generation == token, peer?.request.id == session,
              peerPhase == .streaming, captureTicket == nil else { return }
        captureDue = nil
        guard frameWindow.hasRoom, !sendingFrame else { return }
        lastCaptureRequest = DispatchTime.now().uptimeNanoseconds
        let ticket = UUID(); captureTicket = ticket
        do { try emit(.captureRequested(ticket)) } catch {}
    }

    private func armViewerDeadline(token: UUID, request: UUID, seconds: Int) {
        cancelViewerDeadline()
        let deadlineID = viewerDeadlineID
        viewerDeadline = Task { [weak self] in
            do {
                try await Task.sleep(seconds: TimeInterval(seconds))
                await self?.viewerExpired(token: token, request: request, deadline: deadlineID)
            } catch {}
        }
    }

    /// A static screen sends no frames, so no acknowledgment deadline is armed.
    /// Viewers still ping (ASCII 20) after 15 s without sending, so a minute
    /// of silence means the viewer is gone and the session must not keep
    /// claiming the Mac is shared.
    private static let idleViewerNanoseconds: UInt64 = 60_000_000_000

    private func armIdleViewerDeadline(token: UUID, request: UUID) {
        cancelViewerDeadline()
        let deadlineID = viewerDeadlineID
        viewerDeadline = Task { [weak self] in
            do {
                while true {
                    try await Task.sleep(seconds: 15)
                    guard let self, let silent = await self.viewerIsSilent(token: token, request: request,
                                                                           deadline: deadlineID) else { return }
                    if silent { await self.endViewer(reason: "The viewer stopped responding."); return }
                }
            } catch {}
        }
    }

    /// nil once this watchdog no longer belongs to the current viewer.
    private func viewerIsSilent(token: UUID, request: UUID, deadline: UUID) -> Bool? {
        guard running, generation == token, peer?.request.id == request, viewerDeadlineID == deadline else {
            return nil
        }
        return DispatchTime.now().uptimeNanoseconds - lastViewerActivity >= Self.idleViewerNanoseconds
    }

    private func cancelViewerDeadline() {
        viewerDeadlineID = UUID()
        viewerDeadline?.cancel(); viewerDeadline = nil
    }

    private func viewerExpired(token: UUID, request: UUID, deadline: UUID) async {
        guard running, generation == token, peer?.request.id == request, viewerDeadlineID == deadline else { return }
        await endViewer(reason: "The incoming connection timed out. Ask Windows to connect again.")
    }

    private func relayAddressExpired(token: UUID, relayToken: UUID) async {
        guard running, generation == token, relayGeneration == relayToken, relayAddress == nil else { return }
        await relayEnded(reason: "The incoming relay did not provide an address. Ask Windows to connect again.")
    }

    private func registrationExpired(_ token: UUID) async {
        guard running, generation == token, !diagnostics.registered else { return }
        await finish(Failure.timedOut)
    }

    private func endViewer(reason: String?) async {
        let old = peer
        peer = nil; peerPhase = .none; controlAllowed = false
        sessionToolsGate.reset()
        sideSwitch.reset()
        clipboardAllowed = false
        files.reset(); fileOutbox.removeAll(); fileSendRevision = UUID(); fileSending = false
        controlRevision = UUID(); initializationID = UUID()
        frameWindow.reset(); captureTicket = nil; pendingFrame = nil; lastFrame = nil; lastInput = nil
        cancelViewerDeadline()
        cancelCaptureTimer()
        cancelPendingPointerMove()
        droppedInputTracker.reset()
        try? emit(.releaseInput)
        if old != nil { try? emit(.viewerEnded(reason)) }
        if let old { try? await send(MultipartPayload.encode([Data([27])]), route: old.route) }
    }

    private func relayEnded(reason: String? = nil) async {
        diagnostics.lastRelayError = reason
        relayGeneration = UUID()
        relayDeadline?.cancel(); relayDeadline = nil
        let old = relay; relay = nil; relayAddress = nil; relayRequest = nil
        await endViewer(reason: reason ?? "The incoming relay disconnected.")
        await old?.close()
    }

    private func keepalive(_ token: UUID) async {
        guard running, generation == token else { return }
        if commandLink.isDead { await finish(Failure.relayUnavailable); return }
        commandLink.keepaliveSent()
        do {
            try await command?.send(RelayKeepalive.commandEnvelope())
        } catch {
            if generation == token { await finish(error) }
            return
        }
        guard running, generation == token else { return }
        diagnostics.commandKeepalives += 1
        let transport = relay; let relayToken = relayGeneration
        do { try await transport?.send(RelayKeepalive.relayEnvelope) }
        catch {
            if generation == token, relayGeneration == relayToken { await relayEnded() }
        }
    }

    // MARK: In-process viewer for tests

    private var loopback: (@Sendable (Data) async throws -> Void)?

    /// Runs the real peer state machine without servers: tests play the viewer.
    func startLoopback(registration: ClientRegistration.Request,
                       send: @escaping @Sendable (Data) async throws -> Void) -> AsyncThrowingStream<Event, any Swift.Error> {
        configuration = Configuration(registration: registration)
        running = true; generation = UUID(); loopback = send
        let pair = AsyncThrowingStream<Event, any Swift.Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        events = pair.continuation
        return pair.stream
    }

    func receiveLoopback(_ payload: Data) async throws {
        guard running else { return }
        try await consumePeer(payload, route: Route(address: RelayIPv4Address("127.0.0.1"), port: 1), token: generation)
    }

    private func send(_ payload: Data, route: Route) async throws {
        if let loopback { try await loopback(payload); return }
        guard let relay else { throw Failure.notConnected }
        try await relay.send(RelayEnvelope.forward(address: route.address, port: route.port,
                                                    formatFlag: false, payload: payload).encode())
    }

    private func sendCommand(_ payload: Data) async throws {
        guard let command else { throw Failure.notConnected }
        try await command.send(RelayEnvelope.encodeSystem(payload: LegacyCommandCipher.desktopServerCommands.encrypt(payload),
                                                          formatFlag: false))
    }

    private func emit(_ event: Event) throws {
        // A coalesced pointer move must never overtake a later click, key or
        // state event: deliver the newest position first, in order.
        if !Self.isPointerMoveEvent(event) { try flushPendingPointerMove() }
        try publish(event)
    }

    /// Raw stream delivery under the host drop policy: dropping a realtime event
    /// never ends the session; dropping a state event still does, because the UI
    /// would otherwise miss a lifecycle transition.
    private func publish(_ event: Event) throws {
        switch events?.yield(event) {
        case .some(.dropped):
            switch HostEventDelivery.delivery(for: event) {
            case .critical:
                events?.finish(throwing: Failure.slowConsumer)
                throw Failure.slowConsumer
            case .realtime:
                diagnostics.droppedRealtimeEvents += 1
                if case .input = event {
                    diagnostics.droppedInputEvents += 1
                    if droppedInputTracker.droppedInputNeedsRelease() {
                        // Best effort: ask the local injector to release anything
                        // that may still be held. Losing this hint is harmless.
                        _ = events?.yield(.releaseInput)
                    }
                }
            }
        case .some(.terminated):
            throw CancellationError()
        case .some(.enqueued):
            if case .input = event { droppedInputTracker.didDeliverInput() }
        case .none:
            // Session is finishing; no consumer remains to deliver to.
            return
        @unknown default:
            return
        }
    }

    /// Queues a pointer move for coalescing, or delivers any other input at once.
    private func deliverInput(session: UUID, payload: Data) throws {
        if HostInputCoalescing.isPointerMovePayload(payload) {
            pendingPointerMove = (session, payload)
            schedulePointerMoveFlush()
            return
        }
        try emit(.input(session: session, payload: payload))
    }

    private func schedulePointerMoveFlush() {
        // Throttle, never debounce: restarting the timer on every move held the
        // pointer back for as long as the mouse kept moving.
        guard pointerMoveFlushTask == nil else { return }
        let token = generation
        pointerMoveFlushTask = Task { [weak self] in
            do { try await Task.sleep(seconds: HostInputCoalescing.pointerMoveFlushDelay) } catch { return }
            await self?.flushPointerMove(token: token)
        }
    }

    private func flushPointerMove(token: UUID) {
        guard generation == token else { return }
        try? flushPendingPointerMove()
    }

    private func flushPendingPointerMove() throws {
        pointerMoveFlushTask?.cancel(); pointerMoveFlushTask = nil
        guard let pending = pendingPointerMove else { return }
        pendingPointerMove = nil
        try publish(.input(session: pending.session, payload: pending.payload))
    }

    private func cancelPendingPointerMove() {
        pointerMoveFlushTask?.cancel(); pointerMoveFlushTask = nil
        pendingPointerMove = nil
    }

    private static func isPointerMoveEvent(_ event: Event) -> Bool {
        guard case let .input(_, payload) = event else { return false }
        return HostInputCoalescing.isPointerMovePayload(payload)
    }

    private func finish(_ error: (any Swift.Error)?) async {
        guard running else { return }
        running = false; generation = UUID(); relayGeneration = UUID()
        commandTask?.cancel(); commandTask = nil
        relayTask?.cancel(); relayTask = nil
        heartbeat?.cancel(); heartbeat = nil
        registrationDeadline?.cancel(); registrationDeadline = nil
        relayDeadline?.cancel(); relayDeadline = nil
        cancelViewerDeadline()
        cancelCaptureTimer()
        cancelPendingPointerMove()
        droppedInputTracker.reset()
        controlAllowed = false; peer = nil; peerPhase = .none
        sessionToolsGate.reset()
        sideSwitch.reset()
        clipboardAllowed = false
        files.reset(); fileOutbox.removeAll(); fileSendRevision = UUID(); fileSending = false
        pendingFrame = nil; lastFrame = nil; captureTicket = nil; frameWindow.reset()
        configuration = nil; relayRequest = nil; relayAddress = nil
        defaultRelayAddresses = ""; defaultRelayHostnames = ""
        let command = self.command; self.command = nil
        let relay = self.relay; self.relay = nil
        let output = events; events = nil
        if let error { output?.finish(throwing: error) } else { output?.finish() }
        await command?.close(); await relay?.close()
    }

    private static func systemTag(_ payload: Data) -> String {
        let tag = payload.prefix { $0 != 58 }
        guard tag.count <= 3, !tag.isEmpty, tag.allSatisfy({ (48...57).contains($0) }) else { return "other" }
        return String(decoding: tag, as: UTF8.self)
    }
    private static func peerTag(_ payload: Data) -> String {
        let tag = payload.prefix { $0 != 124 }
        guard tag.count <= 3, !tag.isEmpty, tag.allSatisfy({ (48...57).contains($0) }) else { return "other" }
        return String(decoding: tag, as: UTF8.self)
    }
    private static func supportedVersion(_ version: String) -> Bool {
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy({ (48...57).contains($0) }) }) else { return false }
        let values = fields.compactMap { Int($0) }
        return values.count == 3 && values[0] >= 6
    }
}

/// Delay between a viewer frame acknowledgment and the next host capture.
/// Acknowledgment is the real backpressure (`HostFrameWindow`, no queue of
/// stale frames), so these delays only keep the capture loop from spinning; they
/// are not a fixed frame-rate limit. A pixel-identical capture waits longer
/// before re-checking the screen so an idle desktop is not captured continuously.
struct HostCapturePacing: Sendable, Equatable {
    /// Delay before re-capturing after the viewer acknowledged a sent frame.
    let changedFrameDelay: TimeInterval
    /// Delay before re-checking the screen after a capture produced no changes.
    let unchangedFrameDelay: TimeInterval

    static let standard = HostCapturePacing(changedFrameDelay: 0.04, unchangedFrameDelay: 0.25)

    init(changedFrameDelay: TimeInterval = 0.04, unchangedFrameDelay: TimeInterval = 0.25) {
        self.changedFrameDelay = changedFrameDelay
        self.unchangedFrameDelay = unchangedFrameDelay
    }

    func delay(afterFrameChanged changed: Bool) -> TimeInterval {
        changed ? changedFrameDelay : unchangedFrameDelay
    }

    /// How soon after input the screen is captured, and how often it is checked
    /// while the result may still appear.
    let inputDelay: TimeInterval = 0.03
    private static let inputSettleTime: TimeInterval = 0.6

    /// Keeps captures `changedFrameDelay` apart, with a short breather when a
    /// capture and send already took longer.
    func delay(sinceLastCapture elapsed: TimeInterval) -> TimeInterval {
        min(changedFrameDelay, max(0.01, changedFrameDelay - elapsed))
    }

    func unchangedDelay(sinceLastInput elapsed: TimeInterval?) -> TimeInterval {
        guard let elapsed, elapsed < Self.inputSettleTime else { return unchangedFrameDelay }
        return min(changedFrameDelay, unchangedFrameDelay)
    }
}

/// Frame-number policy when the host sends a fresh screen initialization.
/// The Windows decoder requires each incoming frame number to be exactly the
/// previous one plus one and only restarts its counter for a new viewer session
/// (see `ModernScreenRenderer.resetFrameNumber`). A display/layout change during
/// an existing stream therefore keeps the current number, while approval and a
/// viewer re-login start from the first number again.
enum HostFrameNumberPolicy {
    enum Reinitialization: Sendable, Equatable {
        case freshApproval
        case viewerRelogin
        case displayLayoutChange
    }

    static func resetsSequence(for reason: Reinitialization) -> Bool {
        switch reason {
        case .freshApproval, .viewerRelogin: return true
        case .displayLayoutChange: return false
        }
    }
}

/// Which host session events may be dropped when the UI consumer falls behind.
/// Realtime events are superseded by the next one (a dropped position or
/// progress tick loses nothing); state events are lifecycle transitions and
/// must keep their fatal slow-consumer behaviour.
enum HostEventDelivery: Sendable, Equatable {
    case critical
    case realtime

    static func delivery(for event: UltraViewerHostSession.Event) -> HostEventDelivery {
        switch event {
        case .input, .typing, .fileProgress:
            return .realtime
        case .status, .registered, .request, .connected, .captureRequested, .releaseInput,
             .viewerEnded, .chat, .clipboard, .fileOffer, .fileCompleted, .fileCanceled,
             .fileFailed, .sideSwitchRequested:
            return .critical
        }
    }
}

/// At most one `.releaseInput` hint per contiguous burst of dropped input: if the
/// consumer resumes and accepts input again, the next drop may ask for a release
/// again. A dropped move alone does not imply held keys, but the host cannot tell
/// which event was dropped, so one conservative hint is enough.
struct HostDroppedInputTracker: Equatable, Sendable {
    private var announcedRelease = false

    mutating func didDeliverInput() { announcedRelease = false }

    /// True the first time input is dropped after input was last delivered.
    mutating func droppedInputNeedsRelease() -> Bool {
        guard !announcedRelease else { return false }
        announcedRelease = true
        return true
    }

    mutating func reset() { announcedRelease = false }
}

/// Coalesces a burst of Windows pointer-move messages into one queued position.
/// `8|||512|||...` is the recovered mouse-move text form; every other input
/// payload is delivered immediately to preserve click/key ordering.
enum HostInputCoalescing {
    /// Long enough to merge a burst of moves between two UI consumer turns,
    /// short enough that pointer motion still looks continuous.
    static let pointerMoveFlushDelay: TimeInterval = 0.008
    private static let pointerMovePrefix = Data("8|||512|||".utf8)

    static func isPointerMovePayload(_ payload: Data) -> Bool {
        payload.starts(with: pointerMovePrefix)
    }
}

/// Viewer acknowledgment deadline scaled by frame size: base 20 s plus the time
/// needed to move the frame over a slow-but-progressing uplink. Prevents a
/// multi-megabyte frame from being interrupted on a congested relay.
enum HostViewerDeadline {
    static let baseSeconds = 20
    /// Conservative floor for a link that still makes progress.
    static let minimumThroughputBytesPerSecond = 256 * 1024
    static let maximumSeconds = 180

    static func seconds(forFrameBytes bytes: Int) -> Int {
        let transfer = Double(max(0, bytes)) / Double(minimumThroughputBytesPerSecond)
        let seconds = Double(baseSeconds) + transfer
        let clamped = min(Double(maximumSeconds), seconds)
        return max(baseSeconds, Int(clamped.rounded(.up)))
    }
}

/// Confirmation state separated from transport so replay, decline and stale
/// session behavior can be verified without opening a network connection.
struct HostSideSwitchApprovalGate: Sendable {
    private var pending: (approval: UltraViewerHostSession.SideSwitchApproval,
                          request: RemoteControlCommands.SideSwitchRequest)?
    private var approving: UUID?

    mutating func receive(_ request: RemoteControlCommands.SideSwitchRequest, session: UUID,
                          approvedViewerID: String, isSharing: Bool)
        -> UltraViewerHostSession.SideSwitchApproval? {
        guard isSharing, request.claimedID == approvedViewerID,
              pending == nil, approving == nil else { return nil }
        let approval = UltraViewerHostSession.SideSwitchApproval(id: UUID(), sessionID: session,
                                                                claimedID: request.claimedID)
        pending = (approval, request)
        return approval
    }

    mutating func beginApproval(_ id: UUID, session: UUID) -> RemoteControlCommands.SideSwitchRequest? {
        guard approving == nil, let pending,
              pending.approval.id == id, pending.approval.sessionID == session else { return nil }
        self.pending = nil
        approving = id
        return pending.request
    }

    mutating func decline(_ id: UUID, session: UUID) {
        guard pending?.approval.id == id, pending?.approval.sessionID == session else { return }
        pending = nil
    }

    func isApproving(_ id: UUID) -> Bool { approving == id }

    mutating func completeApproval(_ id: UUID) {
        if approving == id { approving = nil }
    }

    mutating func reset() { pending = nil; approving = nil }
}
