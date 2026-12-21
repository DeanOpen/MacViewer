import Foundation
import OSLog
import Darwin

/// Relay session with an optional encrypted LAN candidate. Ordinary partner
/// Login and complete initialization are required on either selected channel.
public actor UltraViewerRelaySession {
    private static let log = Logger(subsystem: "dev.macviewer.app", category: "session")
    public struct Configuration: Sendable {
        public var registration: ClientRegistration.Request
        public var commandHost: String
        public var listenerPort: UInt16
        public var localScreenWidth: Int32
        public var localScreenHeight: Int32
        public var displayName: String
        public var enableLANDirect: Bool
        /// Development-only private packet capture; the app leaves this nil.
        public var captureDirectory: URL?

        public init(registration: ClientRegistration.Request,
                    commandHost: String = "functions3.ultraviewer.net", listenerPort: UInt16 = 443,
                    localScreenWidth: Int32, localScreenHeight: Int32, displayName: String,
                    captureDirectory: URL? = nil, enableLANDirect: Bool = true) {
            self.registration = registration
            self.commandHost = commandHost
            self.listenerPort = listenerPort
            self.localScreenWidth = localScreenWidth
            self.localScreenHeight = localScreenHeight
            self.displayName = displayName
            self.captureDirectory = captureDirectory
            self.enableLANDirect = enableLANDirect
        }
    }

    public struct Peer: Sendable {
        public let displayName: String?
        public let version: String
        public let width: Int
        public let height: Int
        public let virtualLeft: Int32
        public let virtualTop: Int32
        public let supportsBinaryKeyboard: Bool
        public let allowsRemoteInput: Bool
        public let monitors: [RemoteMonitor]
    }

    public enum Event: Sendable {
        case status(String)
        case accepted(Peer)
        case screenChanged(Peer)
        /// A new screen is ready. Call `take()` for the newest bitmap; frames
        /// that arrived while the consumer was busy are skipped.
        case frame(LatestScreenFrame)
        case inputPermission(Bool)
        case chat(String)
        case typing(Bool)
        case clipboard(String)
        case computerAudio(Data)
        case cursor(CursorMessage)
        /// Round trip of the latest peer ping, in milliseconds.
        case latency(Double)
        case sideSwitchRequested(RemoteControlCommands.SideSwitchRequest)
        case fileOffer(FileTransferOffer)
        /// Bytes moved so far for a transfer in either direction.
        case fileProgress(transferID: String, bytes: Int64)
        case fileCompleted(transferID: String)
        case fileCanceled(transferID: String)
        case fileFailed(transferID: String, reason: String)
    }

    public struct Diagnostics: Sendable, Encodable {
        public var registrationAccepted = false
        public var lookupStatus: Int32?
        public var peerTransportOpened = false
        public var loginSent = false
        public var peerAccepted = false
        public var decodedFrames = 0
        public var receivedCommands: [UInt8] = []
        public var latestPartLengths: [Int] = []
        public var ignoredSources = 0
        public var relayKeepalivesSent = 0
        public var commandKeepalivesSent = 0
        public var relayPongsReceived = 0
        public var screenRefreshes = 0
        public var lastScreenFailure: String?
        public var chatMessagesSent = 0
        public var chatMessagesReceived = 0
        public var clipboardMessagesSent = 0
        public var clipboardMessagesReceived = 0
        public var relayRoundTripMilliseconds: Double?
        public var peerRoundTripMilliseconds: Double?
        public var decodeNanoseconds: UInt64 = 0
        public var maximumDecodeNanoseconds: UInt64 = 0
        public var screenPayloadBytes: UInt64 = 0
        public var lanDirectAdvertised = false
        public var lanDirectCandidates = 0
        public var lanDirectLoginSent = false
        public var lanDirectActive = false
        public var lanDirectFallbacks = 0
        /// The command (ID server) socket ended after the lookup; the session
        /// continued on its relay or direct channel.
        public var commandLinkLost = false
        /// Why the latest session ended, or nil for a local close.
        public var closeReason: String?
    }

    public enum Failure: Swift.Error, LocalizedError {
        case alreadyOpen, invalidPartner, notConnected, timedOut, closed
        /// The UltraViewer service closed its connection before the lookup finished.
        case commandClosed
        /// The relay carrying the session closed its connection.
        case relayClosed
        /// The Windows computer sent an explicit end-of-session command.
        case endedByPeer
        case wrongPassword, lookupRejected(Int32), invalidLookupRoute, partnerBlocked
        /// The ID server answered the registration with command 60, a security
        /// check (the Windows client's CAPTCHA). Retry after it is completed.
        case verificationRequired(UltraViewerVerification.Challenge)
        case unsupportedVersion, malformedInitialization, consumerTooSlow, viewOnly

        public var errorDescription: String? {
            switch self {
            case .alreadyOpen: "A remote session is already open."
            case .invalidPartner: "Enter the Windows computer's UltraViewer ID and password."
            case .notConnected: "The Windows session is not connected."
            case .timedOut: "The Windows connection timed out."
            case .closed: "The remote computer disconnected."
            case .commandClosed: "The UltraViewer service closed the connection before the Windows computer was found."
            case .relayClosed: "The relay connection to the Windows computer closed."
            case .endedByPeer: "The Windows computer ended the session."
            case .wrongPassword: "UltraViewer rejected the partner password."
            case let .lookupRejected(code): Self.lookupText(code)
            case .invalidLookupRoute: "UltraViewer returned an incomplete partner address."
            case .partnerBlocked: "The Windows computer blocked this connection."
            case .verificationRequired: UltraViewerVerification.message
            case .unsupportedVersion: "This Windows UltraViewer version is not supported yet."
            case .malformedInitialization: "The Windows computer returned incomplete screen information."
            case .consumerTooSlow: "The remote session could not deliver its status updates."
            case .viewOnly: "The Windows computer has enabled view-only access."
            }
        }

        /// The lookup reply's status, as the Windows client's frmMain explains it
        /// (Form1.ManipulateTargetInfo picks a Language.ini line for each code).
        static func lookupText(_ code: Int32) -> String {
            switch code {
            case 0, 11: "The partner computer is not running UltraViewer or is not connected to the internet. Check the ID and ask the partner to open UltraViewer."
            case 3: "UltraViewer does not recognise this partner ID. Check the ID and try again."
            case 5: "The partner uses a newer UltraViewer version than this app supports."
            case 8, 10: "UltraViewer refused the connection because of the partner's license."
            default: "UltraViewer declined the partner lookup (code \(code))."
            }
        }
    }

    private enum Phase { case closed, registering, lookup, login, active }
    private var phase = Phase.closed
    private var generation = UUID()
    private var configuration: Configuration?
    private var commandTransport: FramedTCPTransport?
    private var peerTransport: FramedTCPTransport?
    private var directTransport: TCPDirectPeerTransport?
    private var directTask: Task<Void, Never>?
    private var directLoginTask: Task<Void, Never>?
    private var directDeadline: Task<Void, Never>?
    private var directWindow: Task<Void, Never>?
    private var directState = LANDirectUpgradeState()
    private var directPendingInitialization: (id: UUID, payload: Data)?
    private var relayReady = false
    private var relayFailed = false
    private var relayInitializationSuspended = false
    private var pendingRelayInitialization: (payload: Data, parts: [Data], address: RelayIPv4Address, port: UInt16)?
    private enum PeerSource: Equatable { case relay, direct(UUID) }
    private var commandTask: Task<Void, Never>?
    private var peerTask: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    /// Liveness policy and its periodic ticker; active only while streaming.
    private var stall: RelayStallWatchdog?
    private var stallTask: Task<Void, Never>?
    /// True after the one recovery attempt so it is never repeated.
    private var stallRecovering = false
    private var events: AsyncThrowingStream<Event, any Swift.Error>.Continuation?
    private var latestFrame = LatestScreenFrame()
    private var renderer: ModernScreenRenderer?
    /// Screen dictionary used to build the current renderer. Frame main pixels
    /// are decompressed off the actor, so that detached call needs the same
    /// dictionary to stay byte-identical to the inline renderer path.
    private var screenDictionary: Data?
    private var registrationReply: ClientRegistration.Reply?
    private var peerInfo: PeerLookup.PeerInfo?
    private var targetAddress: RelayIPv4Address?
    private var targetPort: UInt16?
    private var targetID = ""
    private var password = ""
    private var connectionHash = ""
    private var correlation: Int32 = 0
    private var remoteViewOnly = false
    private var clipboardAllowed = false
    private var audioDecoder: G722Decoder?
    private var audioEnabled = false
    private var relayPingStarted: UInt64?
    private var peerPingStarted: UInt64?
    private var heartbeatTicks = 0
    private var capturedCommands: Set<UInt8> = []
    private var files = FileTransferEngine()
    private var fileOutbox: [FileTransferMessage] = []
    private var fileSending = false
    private var fileSendRevision = UUID()
    public private(set) var diagnostics = Diagnostics()
    /// Reinitializing an already authenticated peer changes only the screen;
    /// pending files/chat remain available on that same selected route.
    private var canUseSessionTools: Bool {
        diagnostics.peerAccepted && (phase == .active || phase == .login)
    }

    public init() {}

    public func connect(configuration: Configuration, partnerID: String, password: String)
        throws -> AsyncThrowingStream<Event, any Swift.Error> {
        guard phase == .closed else { throw Failure.alreadyOpen }
        guard !partnerID.isEmpty, partnerID.utf8.count <= 64,
              partnerID.utf8.allSatisfy({ (48...57).contains($0) }), !password.isEmpty else {
            throw Failure.invalidPartner
        }
        _ = try configuration.registration.encode()
        guard !configuration.registration.usesProxy else { throw Failure.invalidLookupRoute }
        self.configuration = configuration
        self.targetID = partnerID
        self.password = password
        self.connectionHash = Self.randomString(count: 16, alphabet: Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"))
        self.correlation = Int32.random(in: 1...Int32.max)
        self.diagnostics = Diagnostics()
        self.remoteViewOnly = false
        self.clipboardAllowed = false
        self.audioDecoder = nil
        self.audioEnabled = false
        self.directState = LANDirectUpgradeState()
        self.relayReady = false
        self.relayFailed = false
        self.relayInitializationSuspended = false
        self.pendingRelayInitialization = nil
        self.relayPingStarted = nil; self.peerPingStarted = nil
        self.heartbeatTicks = 0
        self.lastDamageRefresh = nil
        self.stallTask?.cancel(); self.stallTask = nil; self.stall = nil
        self.stallRecovering = false
        self.screenDictionary = nil
        self.capturedCommands = []
        let token = UUID()
        generation = token
        phase = .registering
        // Frames take at most one slot (see LatestScreenFrame), so the rest of
        // the buffer absorbs short UI stalls without dropping chat, clipboard
        // or file events.
        let pair = AsyncThrowingStream<Event, any Swift.Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        events = pair.continuation
        latestFrame = LatestScreenFrame()
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.close(ifGeneration: token) } }
        commandTask = Task { [weak self] in await self?.begin(configuration, token: token) }
        return pair.stream
    }

    public func send(_ applicationPayload: Data) async throws {
        // During an authenticated screen refresh the adapter must still be able
        // to release held input, after its control permission has been suspended.
        guard diagnostics.peerAccepted, phase == .active || phase == .login else {
            throw Failure.notConnected
        }
        try await sendToPeer(applicationPayload)
    }

    /// Renegotiate a complete screen using the established clear-mode Login path.
    /// Retain the authenticated identity, but suspend control until initialization.
    /// Damaged frames ask for a full screen at most every ten seconds. Frames
    /// in between are dropped (or drawn without their atlas), never fatal.
    private static let damageRefreshNanoseconds: UInt64 = 10_000_000_000
    private var lastDamageRefresh: UInt64?

    private func refreshScreenAfterDamage() async throws {
        let now = DispatchTime.now().uptimeNanoseconds
        if let last = lastDamageRefresh, now - last < Self.damageRefreshNanoseconds { return }
        lastDamageRefresh = now
        try await refreshScreen()
    }

    public func refreshScreen() async throws {
        guard phase == .active else { throw Failure.notConnected }
        let token = generation
        diagnostics.screenRefreshes += 1
        renderer = nil
        phase = .login
        try emit(.inputPermission(false))
        try emit(.status("Refreshing the Windows screen…"))
        armDeadline(token)
        try await login(controlMode: -1, clearControlMode: true, token: token)
    }

    /// Tells an active host that this viewer is leaving, then closes.
    public func close() async {
        if phase == .active {
            let message = RemoteControlCommands.endSession
            try? await sendToPeer(message.payload, formatFlag: message.formatFlag)
        }
        await finish(nil)
    }

    public func sendChat(_ text: String) async throws {
        guard canUseSessionTools else { throw Failure.notConnected }
        let message = try ChatProtocol.viewerToHost(text: text)
        try await sendToPeer(message.payload, formatFlag: message.formatFlag)
        diagnostics.chatMessagesSent += 1
    }

    public func sendTyping(_ typing: Bool) async throws {
        guard canUseSessionTools else { throw Failure.notConnected }
        let message = ChatProtocol.viewerToHostTyping(typing)
        try await sendToPeer(message.payload, formatFlag: message.formatFlag)
    }

    public func sendCommand(_ message: RemoteControlCommands.Message, requiresControl: Bool) async throws {
        guard phase == .active else { throw Failure.notConnected }
        guard !requiresControl || !remoteViewOnly else { throw Failure.viewOnly }
        try await sendToPeer(message.payload, formatFlag: message.formatFlag)
    }

    public func setComputerAudioEnabled(_ enabled: Bool) async throws {
        guard phase == .active else { throw Failure.notConnected }
        let token = generation
        let message = RemoteControlCommands.computerSound(enabled: enabled)
        let previous = audioEnabled
        audioEnabled = enabled
        do { try await sendToPeer(message.payload, formatFlag: message.formatFlag) }
        catch {
            if generation == token { audioEnabled = previous }
            throw error
        }
        guard generation == token, phase == .active else { throw CancellationError() }
    }

    public func setClipboardSharing(_ enabled: Bool) throws {
        guard diagnostics.peerAccepted, phase == .active || phase == .login else { throw Failure.notConnected }
        clipboardAllowed = enabled
    }

    public func sendClipboard(_ text: String) async throws {
        guard canUseSessionTools, clipboardAllowed else { throw Failure.notConnected }
        let message = try ClipboardProtocol.viewerToHost(text)
        try await sendToPeer(message.payload, formatFlag: message.formatFlag)
        diagnostics.clipboardMessagesSent += 1
    }

    private func close(ifGeneration token: UUID) async {
        guard token == generation else { return }
        await finish(nil)
    }

    private func begin(_ config: Configuration, token: UUID) async {
        guard generation == token, phase == .registering else { return }
        do {
            try emit(.status("Registering this Mac…"))
            armDeadline(token, seconds: 45)
            let opened = try await RelayCommandConnection.openRegistered(host: config.commandHost,
                port: config.listenerPort,
                security: .tls(serverName: "ultraviewer", certificateName: "functions3.ultraviewer.net"),
                initialRequest: RelayHTTPPreamble.request(host: "functions3.ultraviewer.net"),
                registration: try config.registration.relayEnvelope(cipher: .desktopServerCommands))
            let transport = opened.transport, stream = opened.stream
            guard generation == token, phase != .closed else { await transport.close(); return }
            commandTransport = transport
            armDeadline(token)
            try await consumeCommand(opened.firstFrame, token: token)
            for try await frame in stream {
                try Task.checkCancellation()
                guard generation == token, phase != .closed else { return }
                try await consumeCommand(frame, token: token)
            }
            guard generation == token, phase != .closed else { return }
            if lookupCompleted { await commandLinkEnded(token: token); return }
            await finish(Failure.commandClosed)
        } catch {
            guard generation == token else { return }
            if lookupCompleted, !(error is CancellationError) {
                await commandLinkEnded(token: token)
                return
            }
            await finish(error)
        }
    }

    /// After the lookup, the session runs on the relay (or LAN direct) channel.
    /// The command socket carries nothing the viewer needs from then on.
    private var lookupCompleted: Bool {
        peerInfo != nil && (phase == .login || phase == .active)
    }

    /// Losing the command socket after the lookup must not end an authenticated
    /// session. Drop it and keep the relay/direct channel running.
    private func commandLinkEnded(token: UUID) async {
        guard token == generation, phase != .closed else { return }
        diagnostics.commandLinkLost = true
        let transport = commandTransport
        commandTransport = nil
        await transport?.close()
    }

    private func consumeCommand(_ bytes: Data, token: UUID) async throws {
        guard case let .system(payload) = try RelayEnvelope.decode(bytes),
              let config = configuration else {
            Self.log.notice("Command frame without a system payload in phase \(String(describing: self.phase), privacy: .public)")
            return
        }
        // Only the command tag; the rest can carry IDs and addresses.
        Self.log.notice("Command \(String(decoding: payload.prefix { $0 != 58 }.prefix(4), as: UTF8.self), privacy: .public) in phase \(String(describing: self.phase), privacy: .public)")
        if phase == .registering, let challenge = UltraViewerVerification.Challenge(command: payload) {
            throw Failure.verificationRequired(challenge)
        }
        if phase == .registering, payload.starts(with: Data("3:".utf8)) {
            let reply = try ClientRegistration.Reply.parse(payload)
            registrationReply = reply
            diagnostics.registrationAccepted = true
            phase = .lookup
            try emit(.status("Finding the Windows computer…"))
            let directDetails = await prepareLANDirect(config, registration: reply, token: token)
            guard generation == token, phase == .lookup else { return }
            let lookup = PeerLookup.Request(targetID: targetID, credential: .password(password),
                clientVersion: config.registration.clientVersion,
                licenseContext: config.registration.licenseContext1,
                additionalLicenseContext: config.registration.licenseContext2,
                localID: reply.assignedIDText, localPassword: config.registration.password,
                targetSessionID: -1, correlationNumber: correlation, isReconnect: false,
                referralIDText: "0", paymentTypeText: "0",
                dateTimeOffsetMinutes: Int32(TimeZone.current.secondsFromGMT() / 60),
                objectDictionaryCount: 1, fixedPingList: "", directDetails: directDetails)
            let encrypted = try LegacyCommandCipher.desktopServerCommands.encrypt(lookup.encode())
            armDeadline(token)
            try await commandTransport?.send(RelayEnvelope.encodeSystem(payload: encrypted, formatFlag: false))
        } else if phase == .lookup, payload.starts(with: Data("8:".utf8)) {
            let reply = try PeerLookup.Reply(plaintext: payload)
            guard reply.correlationNumber == correlation else { return }
            diagnostics.lookupStatus = reply.status
            if reply.status == 2 { throw Failure.wrongPassword }
            guard let info = try reply.peerInfo() else { throw Failure.lookupRejected(reply.status) }
            guard let address = try? RelayIPv4Address(info.publicIP),
                  let port = UInt16(exactly: info.targetTCPPort), port != 0,
                  !info.relayIP.isEmpty else { throw Failure.invalidLookupRoute }
            peerInfo = info
            targetAddress = address
            targetPort = port
            phase = .login
            deadline?.cancel()
            await configureLANDirect(info, token: token)
            guard generation == token, phase != .closed else { return }
            peerTask = Task { [weak self] in await self?.beginPeer(info, config: config, token: token) }
        }
    }

    private func prepareLANDirect(_ config: Configuration, registration: ClientRegistration.Reply,
                                  token: UUID) async -> PeerLookup.DirectDetails? {
        guard config.enableLANDirect, TCPDirectPeerTransport.isLANAddress(config.registration.localAddress) else {
            return nil
        }
        let transport = TCPDirectPeerTransport()
        directTransport = transport
        // Independently generated per-session transport key, carried only in the
        // already encrypted command lookup. Never log/capture it or a Login.
        let key = Self.randomString(count: 14, alphabet: Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz"))
        do {
            let opened = try await transport.startListener(localAddress: config.registration.localAddress, encryptionKey: key)
            guard token == generation, phase == .lookup else { await transport.close(); return nil }
            diagnostics.lanDirectAdvertised = true
            directTask = Task { [weak self] in
                do {
                    for try await event in opened.stream {
                        try Task.checkCancellation()
                        guard let self else { return }
                        await self.consumeDirect(event, token: token)
                    }
                    await self?.directListenerEnded(token: token)
                } catch { await self?.directListenerEnded(token: token) }
            }
            return PeerLookup.DirectDetails(commandPublicIP: registration.publicAddress.description,
                commandPublicSourcePort: Int32(registration.publicPort),
                localIP: opened.advertisement.localAddress.description,
                localPort: Int32(opened.advertisement.port), encryptionKey: key)
        } catch {
            if token == generation { directTransport = nil }
            await transport.close()
            return nil // A LAN optimization cannot make relay registration fail.
        }
    }

    private func configureLANDirect(_ peer: PeerLookup.PeerInfo, token: UUID) async {
        guard token == generation, let registrationReply, let transport = directTransport else { return }
        guard let address = LANDirectUpgradeState.peerLANAddress(publicAddress: peer.publicIP,
            ownPublicAddress: registrationReply.publicAddress, details: peer.directDetailsField,
            fallbackAddress: peer.lanIP) else {
            directTransport = nil
            directTask?.cancel(); directTask = nil
            directState = LANDirectUpgradeState()
            await transport.close()
            return
        }
        let rejected = directState.expect(address)
        for id in rejected { await transport.closeCandidate(id) }
        guard token == generation else { return }
        directWindow?.cancel()
        directWindow = Task { [weak self] in
            do {
                try await Task.sleep(seconds: 15)
                await self?.directWindowExpired(token: token)
            } catch {}
        }
        beginDirectLoginIfPossible(token: token)
    }

    private func directWindowExpired(token: UUID) async {
        guard token == generation, phase != .closed, directState.selected == nil else { return }
        // LAN discovery is an initial optimization, not a permanently exposed
        // listener. Stream termination performs scoped candidate fallback.
        await directTransport?.close()
    }

    private func consumeDirect(_ event: TCPDirectPeerTransport.Event, token: UUID) async {
        guard token == generation, phase != .closed, let transport = directTransport else { return }
        switch event {
        case let .connected(id, address):
            diagnostics.lanDirectCandidates += 1
            guard diagnostics.lanDirectCandidates <= 4, directState.connected(id, address: address) else {
                await transport.closeCandidate(id); return
            }
            beginDirectLoginIfPossible(token: token)
        case let .message(id, envelope):
            if directState.loginCandidate == id, !directState.loginSent {
                // A response can race Network's send-completion callback. Hold
                // one small init, but never select it before Login was written.
                if directPendingInitialization == nil, envelope.payload.count <= 65_536,
                   let parts = try? MultipartPayload.decode(envelope.payload),
                   let tag = parts.first, tag == Data([0]) || tag == Data([0, 0]) {
                    directPendingInitialization = (id, envelope.payload)
                }
                return
            }
            guard directState.selected == id || directState.permitsInitialization(from: id) else { return }
            do {
                try await consumeApplication(envelope.payload, source: .direct(id), token: token)
            } catch {
                guard token == generation else { return }
                if directState.selected == id, let failure = error as? Failure {
                    switch failure {
                    case .closed, .endedByPeer, .partnerBlocked, .wrongPassword: await finish(error)
                    default: await directCandidateEnded(id, token: token)
                    }
                } else { await directCandidateEnded(id, token: token) }
            }
        case let .disconnected(id):
            await directCandidateEnded(id, token: token)
        }
    }

    private func beginDirectLoginIfPossible(token: UUID) {
        guard token == generation, phase == .login || phase == .active,
              peerInfo != nil, directTransport != nil, let id = directState.beginLogin() else { return }
        let previouslyAccepted = diagnostics.peerAccepted
        directLoginTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.login(controlMode: previouslyAccepted ? -1 : 0,
                    clearControlMode: false, token: token, source: .direct(id))
                await self.directLoginWasSent(id, token: token)
            } catch { await self.directCandidateEnded(id, token: token) }
        }
        directDeadline?.cancel()
        directDeadline = Task { [weak self] in
            do {
                try await Task.sleep(seconds: 8)
                await self?.directCandidateExpired(id, token: token)
            } catch {}
        }
    }

    private func directLoginWasSent(_ id: UUID, token: UUID) async {
        guard token == generation, directState.markLoginSent(id) else { return }
        diagnostics.lanDirectLoginSent = true
        if let pending = directPendingInitialization, pending.id == id {
            directPendingInitialization = nil
            do { try await consumeApplication(pending.payload, source: .direct(id), token: token) }
            catch { await directCandidateEnded(id, token: token) }
        }
    }

    private func directCandidateExpired(_ id: UUID, token: UUID) async {
        guard token == generation, directState.selected != id else { return }
        await directCandidateEnded(id, token: token)
    }

    private func directCandidateEnded(_ id: UUID, token: UUID) async {
        guard token == generation, directState.candidates[id] != nil else { return }
        let wasLogin = directState.loginCandidate == id
        let wasSelected = directState.remove(id)
        if wasSelected {
            // This state transition must precede the first actor hop below.
            // Otherwise the old relay can re-enter against the direct cache.
            renderer = nil
            phase = .login
            relayInitializationSuspended = true
            pendingRelayInitialization = nil
            do { try emit(.inputPermission(false)) }
            catch { await finish(error); return }
        }
        if wasLogin || wasSelected {
            directDeadline?.cancel(); directDeadline = nil
            directLoginTask?.cancel(); directLoginTask = nil
        }
        if directPendingInitialization?.id == id { directPendingInitialization = nil }
        await directTransport?.closeCandidate(id)
        guard token == generation, phase != .closed else { return }
        if wasSelected {
            diagnostics.lanDirectActive = false
            diagnostics.lanDirectFallbacks += 1
            guard relayReady else { await finish(Failure.closed); return }
            // A failed selected direct channel needs a fresh relay Login/init,
            // not plaintext retry or reuse of a partial direct frame cache.
            do {
                try emit(.status("Restoring the Windows relay connection…"))
                armDeadline(token)
                try await login(controlMode: -1, clearControlMode: true, token: token, source: .relay)
            } catch { if token == generation { await finish(error) } }
        } else {
            if !relayReady, relayFailed { await finish(Failure.closed); return }
            // If direct Login retargeted the native host, restore its relay
            // route without throwing away a still healthy relay renderer.
            if wasLogin, relayReady {
                do {
                    if phase == .login { armDeadline(token) }
                    try await login(controlMode: diagnostics.peerAccepted ? -1 : 0,
                        clearControlMode: false, token: token, source: .relay)
                } catch { if token == generation { await relayEnded(error, token: token) } }
            }
            guard token == generation, phase != .closed else { return }
            beginDirectLoginIfPossible(token: token)
        }
    }

    private func directListenerEnded(token: UUID) async {
        guard token == generation, phase != .closed else { return }
        directTransport = nil
        directTask = nil
        directWindow?.cancel(); directWindow = nil
        let ids = Array(directState.candidates.keys)
        for id in ids { await directCandidateEnded(id, token: token) }
        guard token == generation else { return }
    }

    private func relayEnded(_ error: any Swift.Error, token: UUID) async {
        guard token == generation, phase != .closed else { return }
        relayReady = false
        relayFailed = true
        let transport = peerTransport; peerTransport = nil
        let task = peerTask; peerTask = nil
        task?.cancel()
        await transport?.close()
        guard token == generation, phase != .closed else { return }
        if directState.selected != nil || directState.loginCandidate != nil { return }
        await finish(error)
    }

    private func beginPeer(_ info: PeerLookup.PeerInfo, config: Configuration, token: UUID) async {
        guard generation == token, phase != .closed else { return }
        let transport = FramedTCPTransport()
        peerTransport = transport
        do {
            try emit(.status("Connecting to the Windows computer…"))
            let hostname = info.relayHostname.isEmpty ? "functions3.ultraviewer.net" : info.relayHostname
            let stream = try await transport.open(host: info.relayIP, port: config.listenerPort,
                security: .tls(serverName: "ultraviewer", certificateName: hostname),
                initialRequest: RelayHTTPPreamble.request(host: hostname), expectsHTTPResponse: true)
            guard generation == token, phase != .closed else { await transport.close(); return }
            relayReady = true
            relayFailed = false
            diagnostics.peerTransportOpened = true
            if directState.selected == nil, directState.loginCandidate == nil {
                try emit(.status("Waiting for Windows to accept the session…"))
                // The first Login waits on a person at the host's approval
                // prompt (MacViewer's waits 45 s), not on the network.
                if phase != .active {
                    armDeadline(token, seconds: diagnostics.peerAccepted ? 20 : Self.approvalWaitSeconds)
                }
                try await login(controlMode: 0, clearControlMode: false, token: token, source: .relay)
            }
            for try await frame in stream {
                try Task.checkCancellation()
                guard generation == token, phase != .closed else { return }
                try await consumePeer(frame, token: token)
            }
            if generation == token, phase != .closed { await relayEnded(Failure.relayClosed, token: token) }
        } catch {
            if generation == token { await relayEnded(error, token: token) }
        }
    }

    private func login(controlMode: Int16, clearControlMode: Bool, token: UUID,
                       source: PeerSource? = nil) async throws {
        guard token == generation, phase != .closed,
              let config = configuration, let reply = registrationReply, let peer = peerInfo else {
            throw Failure.notConnected
        }
        let context = PartnerLoginMessage.Context(screenPixelWidth: config.localScreenWidth,
            screenPixelHeight: config.localScreenHeight, desktopMetric: 0,
            screenTwipsPerPixelXText: "15", screenTwipsPerPixelYText: "15",
            formVerticalInset: 0, formHorizontalInset: 0, localID: reply.assignedIDText,
            displayName: config.displayName, controlMode: controlMode, clearControlMode: clearControlMode,
            localUserSID: "", connectionHashKey: connectionHash,
            displayColors: 2, displayQuality: 45, remoteWallpaperDisabled: 0,
            hasDesktopToken: false, partnerSecretToken: peer.partnerSecretToken ?? "",
            clientVersion: config.registration.clientVersion, desktopCounter: 0)
        let nonce = Self.randomString(count: 8, alphabet: Array("0123456789"))
        let message = PartnerLoginMessage(credential: .password(value: password, nonce: nonce), context: context)
        let destination = source ?? directState.selected.map(PeerSource.direct) ?? .relay
        try await sendToPeer(message.encode(), source: destination)
        guard generation == token, phase != .closed else { throw CancellationError() }
        if destination == .relay, relayInitializationSuspended {
            relayInitializationSuspended = false
            if let pending = pendingRelayInitialization {
                pendingRelayInitialization = nil
                try await consumeApplication(pending.payload, parts: pending.parts, source: .relay,
                    relayAddress: pending.address, relayPort: pending.port, token: token)
                guard generation == token, phase != .closed else { throw CancellationError() }
            }
        }
        diagnostics.loginSent = true
    }

    private func consumePeer(_ bytes: Data, token: UUID) async throws {
        let envelope = try RelayEnvelope.decode(bytes)
        if case let .system(payload) = envelope {
            if payload == Data("pong".utf8) {
                diagnostics.relayPongsReceived += 1
                if let started = relayPingStarted {
                    diagnostics.relayRoundTripMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                    relayPingStarted = nil
                }
            }
            return
        }
        guard case let .forward(address, port, _, payload) = envelope else { return }
        // Windows can keep session tools on the original relay while screens
        // use LAN. A known relay may deliver only authenticated auxiliary data;
        // it cannot overwrite direct initialization, permissions or screen ACKs.
        let knownSource = address == targetAddress && port == targetPort
        let parts: [Data]
        do { parts = try MultipartPayload.decode(payload) }
        catch {
            if !knownSource || directState.selected != nil { diagnostics.ignoredSources += 1; return }
            throw error
        }
        guard let command = parts.first?.first else {
            if !knownSource || directState.selected != nil { diagnostics.ignoredSources += 1; return }
            throw Failure.malformedInitialization
        }
        if directState.selected != nil {
            guard AuthenticatedAuxiliaryRoute.permitsRelay(command: command,
                isActive: canUseSessionTools, isKnownSource: knownSource) else { return }
        }
        guard knownSource || (command == 26 && parts.count > 1 && parts[1] == Data(connectionHash.utf8)) else {
            diagnostics.ignoredSources += 1
            return
        }
        if relayInitializationSuspended {
            // Preserve only one bounded response that races the fallback Login
            // write. No relay screen/permission change is applied before it.
            if knownSource, command == 0, payload.count <= 65_536, pendingRelayInitialization == nil {
                pendingRelayInitialization = (payload, parts, address, port)
            }
            return
        }
        try await consumeApplication(payload, parts: parts, source: .relay,
            relayAddress: address, relayPort: port, token: token)
    }

    private func consumeApplication(_ payload: Data, parts suppliedParts: [Data]? = nil,
                                    source: PeerSource, relayAddress: RelayIPv4Address? = nil,
                                    relayPort: UInt16? = nil, token: UUID) async throws {
        guard token == generation, phase != .closed else { return }
        notePeerActivity()
        let parts: [Data]
        if let suppliedParts { parts = suppliedParts }
        else { parts = try MultipartPayload.decode(payload) }
        guard let command = parts.first?.first else { throw Failure.malformedInitialization }
        var upgradingID: UUID?
        if case let .direct(id) = source {
            if directState.selected != id {
                guard directState.permitsInitialization(from: id) else { return }
                // A pending direct candidate can prove acceptance only through
                // a complete ordinary Login initialization. Ignore all screen,
                // permission, chat and input traffic until that point.
                guard command == 0 else {
                    if [22, 27, 39, 41, 54].contains(command) { throw Failure.closed }
                    return
                }
                guard parts.count >= 11 else { throw Failure.malformedInitialization }
                upgradingID = id
            }
        } else if directState.selected != nil {
            guard AuthenticatedAuxiliaryRoute.permitsRelay(command: command,
                isActive: canUseSessionTools,
                isKnownSource: relayAddress == targetAddress && relayPort == targetPort) else { return }
        }
        if diagnostics.receivedCommands.count < 128 { diagnostics.receivedCommands.append(command) }
        diagnostics.latestPartLengths = Array(parts.prefix(32)).map(\.count)
        if command == 0 || command == 1 { try capture(payload, command: command) }
        switch command {
        case 3, 4, 28:
            guard phase == .active, let cursor = try? CursorMessage.decode(parts: parts) else { return }
            try emit(.cursor(cursor))
        case 42, 43:
            guard phase == .active, let message = try? ComputerAudioMessage.decode(parts: parts) else { return }
            switch message {
            case let .encoded(encoded):
                if audioDecoder == nil { audioDecoder = try G722Decoder() }
                // Preserve the predictor state while paused once initialized.
                if let audioDecoder {
                    let pcm = try audioDecoder.decode(encoded)
                    if audioEnabled { try emit(.computerAudio(pcm)) }
                }
            case let .silence(count):
                if audioEnabled { try emit(.computerAudio(Data(repeating: 0, count: count))) }
            }
        case 5, 33:
            guard canUseSessionTools, clipboardAllowed,
                  let text = try? ClipboardProtocol.decodeHostToViewer(parts: parts) else { return }
            diagnostics.clipboardMessagesReceived += 1
            try emit(.clipboard(text))
        case 12, 29, 30:
            guard canUseSessionTools, let event = try? ChatProtocol.decodeViewerParts(parts) else { return }
            switch event {
            case let .message(text): diagnostics.chatMessagesReceived += 1; try emit(.chat(text))
            case let .typing(typing): try emit(.typing(typing))
            }
        case 0:
            guard phase == .login || phase == .active else { return }
            let initialization = try ModernScreenInitialization.decode(parts: parts)
            Logger(subsystem: "dev.macviewer.app", category: "screen").notice(
                "Initialization \(initialization.width)x\(initialization.height) tile \(initialization.tileSize) parts \(parts.count)")
            let geometryChanged = upgradingID != nil || renderer?.width != initialization.width || renderer?.height != initialization.height
            if geometryChanged, parts.count > 13, parts[13].isEmpty { throw Failure.malformedInitialization }
            let version = initialization.targetVersionBytes.map { String(decoding: $0, as: UTF8.self) } ?? ""
            guard Self.version(version, atLeast: [6, 0, 0]) else { throw Failure.unsupportedVersion }
            if geometryChanged {
                let dictionary = try UltraViewerScreenDictionary.load()
                screenDictionary = dictionary
                let fresh = try ModernScreenRenderer(width: initialization.width, height: initialization.height,
                    tileSize: initialization.tileSize, displayColors: 2,
                    lastFrameNumber: upgradingID == nil ? (renderer?.lastFrameNumber ?? ModernScreenRenderer.resetFrameNumber) : ModernScreenRenderer.resetFrameNumber,
                    dictionary: dictionary)
                if let upgradingID {
                    guard directState.selectInitialized(upgradingID) else { return }
                    diagnostics.lanDirectActive = true
                    relayInitializationSuspended = false
                    pendingRelayInitialization = nil
                    directDeadline?.cancel(); directDeadline = nil
                    directWindow?.cancel(); directWindow = nil
                }
                renderer = fresh
            } else {
                try renderer?.setTileSize(parts: [Data([48]), Data([UInt8(initialization.tileSize)])])
            }
            phase = .active
            deadline?.cancel()
            armStallWatchdog(token)
            let previouslyAccepted = diagnostics.peerAccepted
            diagnostics.peerAccepted = true
            if heartbeat == nil {
                heartbeat = Task { [weak self] in
                    // The first ping comes soon so the latency shows right away.
                    var interval: TimeInterval = 2
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(seconds: interval)
                            interval = 10
                            await self?.sendHeartbeat(token)
                        } catch { return }
                    }
                }
            }
            let name = peerInfo.flatMap { Data(base64Encoded: $0.computerNameField) }
                .flatMap { String(data: $0, encoding: .utf8) }
            let monitors = (try? RemoteControlCommands.monitors(
                from: initialization.monitorInformationBytes ?? Data())) ?? []
            // Monitor crops, the visible cursor and reverse input offsets all use
            // this derived origin, so a host that omits parts 9/10 or declares an
            // origin right/below a monitor still crops correctly.
            let origin = RemoteControlCommands.effectiveVirtualOrigin(
                declaredLeft: initialization.virtualLeft ?? 0,
                declaredTop: initialization.virtualTop ?? 0,
                monitors: monitors)
            let peer = Peer(displayName: name, version: version,
                width: initialization.width, height: initialization.height,
                virtualLeft: origin.left, virtualTop: origin.top,
                supportsBinaryKeyboard: Self.version(version, atLeast: [6, 2, 13]),
                allowsRemoteInput: !remoteViewOnly,
                monitors: monitors)
            // Frames for the new screen must not reach the consumer ahead of
            // this event through a frame event that is still queued.
            latestFrame = LatestScreenFrame()
            try emit(previouslyAccepted ? .screenChanged(peer) : .accepted(peer))
            if upgradingID != nil { try emit(.status("Connected directly over the local network.")) }
            else if previouslyAccepted { try emit(.status("Windows screen refreshed.")) }
            if let upgradingID { await directTransport?.selectCandidate(upgradingID) }
            guard token == generation, phase == .active else { return }
            // TCP ConnectionType1: source sends ASCII17 after initialization.
            try await sendToPeer(Data("17".utf8))
            try await applyFileUpdate(FileTransferEngine.Update())
        case 1:
            guard phase == .active, let decodingRenderer = renderer else { return }
            diagnostics.screenPayloadBytes += UInt64(payload.count)
            let decodingStarted = DispatchTime.now().uptimeNanoseconds
            do {
                // Cheap parsing stays on the actor; the zstd expansion (up to the
                // configured decompressed budget) and the JPEG atlas decode run
                // off-actor so input sends and lifecycle events are not queued
                // behind them. The peer loop awaits this call, so at most one
                // frame is in flight.
                let message = try ModernScreenFrameMessage.decode(parts: parts)
                let limits = decodingRenderer.limits
                let dictionary = screenDictionary
                let (rawPixels, atlas) = try await Task.detached(priority: .userInitiated) {
                    (try ModernScreenRenderer.decompressMainPixels(message, limits: limits,
                                                                  dictionary: dictionary),
                     ModernScreenRenderer.decodeAuxiliaryAtlas(message, limits: limits))
                }.value
                // A refresh/re-init may have replaced the renderer or advanced
                // the session while decompression ran. Never apply stale pixels
                // and do not acknowledge the abandoned frame.
                guard token == generation, phase == .active,
                      let renderer, renderer === decodingRenderer else { return }
                let skippedBefore = renderer.skippedAtlases
                let bitmap = try renderer.apply(message, rawPixels: rawPixels, atlas: atlas)
                let elapsed = DispatchTime.now().uptimeNanoseconds - decodingStarted
                diagnostics.decodeNanoseconds += elapsed
                diagnostics.maximumDecodeNanoseconds = max(diagnostics.maximumDecodeNanoseconds, elapsed)
                diagnostics.decodedFrames += 1
                if latestFrame.put(bitmap) { try emit(.frame(latestFrame)) }
                // Backpressure follows successful decoding, so a slow client
                // cannot acknowledge a growing queue of stale screen updates.
                try await sendToPeer(Data("18".utf8))
                if renderer.skippedAtlases != skippedBefore {
                    diagnostics.lastScreenFailure = "auxiliaryAtlasSkipped"
                    try await refreshScreenAfterDamage()
                }
            } catch let error as ModernScreenMessageError {
                // Same staleness rule as success: a frame from a replaced
                // renderer or an older session must not ack or refresh the new one.
                guard token == generation, phase == .active,
                      let renderer, renderer === decodingRenderer else { return }
                diagnostics.lastScreenFailure = String(describing: error)
                try await sendToPeer(Data("18".utf8))
                // A malformed drawing mission must not tear down an
                // authenticated connection. A new full initialization resets the
                // decoder and tile cache together; never continue a damaged cache.
                try await refreshScreenAfterDamage()
            }
        case 20:
            if let started = peerPingStarted {
                let milliseconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                diagnostics.peerRoundTripMilliseconds = milliseconds
                peerPingStarted = nil
                try? emit(.latency(milliseconds))
            }
        case 23:
            guard phase == .active else { return }
            phase = .login
            armDeadline(token)
            try await login(controlMode: -1, clearControlMode: false, token: token)
        case 26:
            guard parts.count > 1, parts[1] == Data(connectionHash.utf8) else { return }
            guard source == .relay, let relayAddress, let relayPort else { return }
            targetAddress = relayAddress
            targetPort = relayPort
            renderer = nil
            if phase == .active {
                phase = .login
                armDeadline(token)
                try await login(controlMode: -1, clearControlMode: true, token: token)
            }
        case 27, 41, 54: throw Failure.endedByPeer
        case 39: throw Failure.partnerBlocked
        case 48:
            // Native stores DefaultFrameWidthHeight whenever 48 arrives, also
            // between a re-login and its initialization.
            try renderer?.setTileSize(parts: parts)
            Logger(subsystem: "dev.macviewer.app", category: "screen").notice(
                "Command 48 tile size \(parts.count > 1 ? Int(parts[1].first ?? 0) : -1), renderer \(self.renderer == nil ? "absent" : "present")")
        case 49:
            guard parts.count > 1, let value = parts[1].first else {
                throw Failure.malformedInitialization
            }
            remoteViewOnly = value != 0
            if phase == .active { try emit(.inputPermission(!remoteViewOnly)) }
        case 13, 14, 15, 16, 21:
            guard canUseSessionTools, let message = FileTransferMessage.decodeHostParts(parts) else { return }
            try await applyFileUpdate(files.consume(message))
        default: break
        }
    }

    private func sendToPeer(_ payload: Data, formatFlag: Bool = false, source: PeerSource? = nil) async throws {
        let destination = source ?? directState.selected.map(PeerSource.direct) ?? .relay
        switch destination {
        case let .direct(id):
            guard directState.selected == id || directState.loginCandidate == id,
                  let transport = directTransport else { throw Failure.notConnected }
            try await transport.send(payload, formatFlag: formatFlag, to: id)
        case .relay:
            guard relayReady, let transport = peerTransport,
                  let address = targetAddress, let port = targetPort else { throw Failure.notConnected }
            try await transport.send(RelayEnvelope.forward(address: address, port: port,
                formatFlag: formatFlag, payload: payload).encode())
        }
    }

    private static let approvalWaitSeconds: TimeInterval = 60

    private func armDeadline(_ token: UUID, seconds: TimeInterval = 20) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do {
                try await Task.sleep(seconds: seconds)
                guard let self else { return }
                await self.expired(token)
            } catch {}
        }
    }

    private func sendHeartbeat(_ token: UUID) async {
        guard token == generation, phase == .active else { return }
        heartbeatTicks += 1
        let pingCommandSocket = heartbeatTicks.isMultiple(of: 6)
        // Preserve an available relay while direct is selected. A relay-only
        // heartbeat failure must not tear down an authenticated direct stream.
        if relayReady, let transport = peerTransport {
            do {
                relayPingStarted = DispatchTime.now().uptimeNanoseconds
                try await transport.send(RelayKeepalive.relayEnvelope)
                guard token == generation else { return }
                diagnostics.relayKeepalivesSent += 1
            } catch {
                await relayEnded(error, token: token)
            }
        }
        guard token == generation, phase == .active else { return }
        do {
            peerPingStarted = DispatchTime.now().uptimeNanoseconds
            try await sendToPeer(Data("20".utf8))
        } catch {
            guard token == generation else { return }
            if let id = directState.selected { await directCandidateEnded(id, token: token) }
            else { await finish(error) }
            return
        }
        // frmMain.tmPingServer: encrypted ASCII2, sixty-second interval. The
        // command socket is not part of the session after the lookup, so a
        // failed keepalive drops only that socket, never the session.
        guard token == generation, phase == .active, pingCommandSocket,
              let command = commandTransport else { return }
        do {
            try await command.send(RelayKeepalive.commandEnvelope())
            guard token == generation else { return }
            diagnostics.commandKeepalivesSent += 1
        } catch {
            await commandLinkEnded(token: token)
        }
    }

    private func expired(_ token: UUID) async {
        guard token == generation, phase != .closed, phase != .active else { return }
        await finish(Failure.timedOut)
    }

    private static func uptimeSeconds() -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private func notePeerActivity() {
        stall?.noteActivity(at: Self.uptimeSeconds())
    }

    /// Starts one liveness watchdog per active screen. Any later initialization
    /// (relay fallback, direct upgrade, refresh) replaces it with a fresh one.
    private func armStallWatchdog(_ token: UUID) {
        stallTask?.cancel()
        stallRecovering = false
        stall = RelayStallWatchdog(start: Self.uptimeSeconds())
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(seconds: 1) } catch { return }
                guard let self else { return }
                let keepTicking = await self.stallStep(token: token)
                if !keepTicking { return }
            }
        }
    }

    private func stopStallWatchdog() {
        stallTask?.cancel()
        stallTask = nil
        stall = nil
        stallRecovering = false
    }

    /// One watchdog step. Returns false only when the session is closed or the
    /// watchdog has acted; after a recovery the ticker keeps running so a peer
    /// that never resumes still reaches `.timedOut`.
    private func stallStep(token: UUID) async -> Bool {
        guard token == generation, phase != .closed, var watchdog = stall else { return false }
        let action = watchdog.tick(at: Self.uptimeSeconds())
        stall = watchdog
        switch action {
        case .none:
            return true
        case .recover:
            // One-shot recovery: perform it only from the active phase and only
            // once. Otherwise (e.g. a protocol-initiated re-login is already in
            // progress) just wait for activity or the recovery limit.
            guard !stallRecovering else { return true }
            stallRecovering = true
            guard phase == .active else { return true }
            try? emit(.status("The Windows screen is not responding. Refreshing…"))
            do {
                try await refreshScreen()
            } catch {
                if token == generation { await finish(error) }
                return false
            }
            // Keep ticking: if the refreshed initialization never arrives, the
            // policy fires .timedOut after recoveryLimit of continued silence.
            return true
        case .timedOut:
            await finish(Failure.timedOut)
            return false
        }
    }

    private func emit(_ event: Event) throws {
        if case let .status(text) = event { Self.log.notice("Status: \(text, privacy: .public)") }
        switch events?.yield(event) {
        case .terminated: throw CancellationError()
        case .dropped:
            switch event {
            // Clear the dropped frame so the next one is announced again.
            case let .frame(latest): _ = latest.take()
            // Losing one only skips a moment of sound, cursor or progress.
            case .computerAudio, .cursor, .fileProgress: break
            default: throw Failure.consumerTooSlow
            }
        default: break
        }
    }

    private func finish(_ error: (any Swift.Error)?) async {
        guard phase != .closed else { return }
        Self.log.notice("Session ended in phase \(String(describing: self.phase), privacy: .public): \(error.map { String(describing: $0) } ?? "closed", privacy: .public)")
        phase = .closed
        diagnostics.closeReason = error.map { String(describing: $0) }
        files.reset(); fileOutbox.removeAll(); fileSendRevision = UUID(); fileSending = false
        generation = UUID()
        deadline?.cancel(); deadline = nil
        heartbeat?.cancel(); heartbeat = nil
        stopStallWatchdog()
        commandTask?.cancel(); commandTask = nil
        peerTask?.cancel(); peerTask = nil
        directTask?.cancel(); directTask = nil
        directLoginTask?.cancel(); directLoginTask = nil
        directDeadline?.cancel(); directDeadline = nil
        directWindow?.cancel(); directWindow = nil
        let command = commandTransport; commandTransport = nil
        let peer = peerTransport; peerTransport = nil
        let direct = directTransport; directTransport = nil
        directState = LANDirectUpgradeState()
        directPendingInitialization = nil
        relayReady = false; relayFailed = false
        relayInitializationSuspended = false; pendingRelayInitialization = nil
        diagnostics.lanDirectActive = false
        password = ""; targetID = ""; connectionHash = ""
        clipboardAllowed = false
        audioEnabled = false; audioDecoder = nil
        relayPingStarted = nil; peerPingStarted = nil
        renderer = nil; screenDictionary = nil; configuration = nil; peerInfo = nil; registrationReply = nil
        targetAddress = nil; targetPort = nil
        let output = events; events = nil
        if let error { output?.finish(throwing: error) } else { output?.finish() }
        await command?.close()
        await peer?.close()
        await direct?.close()
    }

    private static func randomString(count: Int, alphabet: [Character]) -> String {
        String((0..<count).map { _ in alphabet.randomElement()! })
    }

    /// Offers a regular file, then reads bounded parts after the peer accepts.
    public func sendFile(_ url: URL) async throws -> FileTransferOffer {
        guard canUseSessionTools else { throw Failure.notConnected }
        let (offer, update) = try files.offerFile(url)
        do { try await applyFileUpdate(update) }
        catch { _ = files.cancel(offer.transferID); throw error }
        return offer
    }

    /// The caller chose this destination explicitly. Existing files are preserved.
    public func acceptFile(_ transferID: String, to destination: URL) async throws {
        guard canUseSessionTools else { throw Failure.notConnected }
        let update = try files.accept(transferID, to: destination)
        do { try await applyFileUpdate(update) }
        catch { _ = files.cancel(transferID); throw error }
    }

    public func cancelFile(_ transferID: String) async throws {
        let update = files.cancel(transferID)
        guard canUseSessionTools else { return }
        try await applyFileUpdate(update)
    }

    /// Queue the whole batch before any await. An ACK may reenter this actor
    /// while a socket send is suspended, but can only append after this batch.
    private func applyFileUpdate(_ update: FileTransferEngine.Update) async throws {
        for event in update.events {
            switch event {
            case let .offer(offer): try emit(.fileOffer(offer))
            case let .progress(id, bytes): try emit(.fileProgress(transferID: id, bytes: bytes))
            case let .completed(id): try emit(.fileCompleted(transferID: id))
            case let .canceled(id):
                fileOutbox.removeAll { $0.transferID == id }
                try emit(.fileCanceled(transferID: id))
            case let .failed(id, reason):
                fileOutbox.removeAll { $0.transferID == id }
                try emit(.fileFailed(transferID: id, reason: reason))
            }
        }
        fileOutbox.append(contentsOf: update.messages)
        guard !fileSending else { return }
        fileSending = true
        let revision = fileSendRevision
        defer { if fileSendRevision == revision { fileSending = false } }
        while canUseSessionTools, fileSendRevision == revision, !fileOutbox.isEmpty {
            let message = fileOutbox.removeFirst()
            let encoded = try message.encode(for: .viewer)
            try await sendToPeer(encoded.payload, formatFlag: encoded.formatFlag)
        }
    }

    private func capture(_ payload: Data, command: UInt8) throws {
        guard let directory = configuration?.captureDirectory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let first = !capturedCommands.contains(command)
        let name = first ? "command-\(command).multipart" : "latest-command-\(command).multipart"
        let path = directory.appendingPathComponent(name).path
        let flags = O_WRONLY | O_CREAT | O_NOFOLLOW | (first ? O_EXCL : O_TRUNC)
        let descriptor = Darwin.open(path, flags, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: payload)
        capturedCommands.insert(command)
    }

    private static func version(_ text: String, atLeast required: [Int]) -> Bool {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3 else { return false }
        let values = fields.compactMap { Int($0) }
        guard values.count == 3, values.allSatisfy({ $0 >= 0 }) else { return false }
        return !values.lexicographicallyPrecedes(required)
    }
}

/// UltraViewer's security check (the Windows client's frmCaptcha), shared by
/// the viewer and host sessions.
///
/// The ID server can answer registration with command `60:<esc>:<extra>`.
/// The Windows client (frmMain, around 0x6769b7) then opens
/// `…/api/enter_captcha.aspx?lang=<CurrentLanguageBrief>&version=<App version>
/// &extra=<extra>&esc=<esc>` in a web view. The page answers through
/// `window.external.FromJS_CaptchaCorrect(a, b)` or by including
/// `//captcha_correct::a::b||` in the page (VChatBrowser.ManualGetCaptchaCorrectResponse).
/// The callback at 0x7d4880 keeps `b`, and every later registration sends it as
/// field 27 until another check replaces it.
public enum UltraViewerVerification {
    public static let message = "UltraViewer is asking for a security check. Complete it to continue."

    public struct Challenge: Sendable, Equatable {
        public var esc: String
        public var extra: String
        public init(esc: String, extra: String) { self.esc = esc; self.extra = extra }

        /// Fields of the decrypted `60:` system command; missing fields stay empty.
        public init?(command payload: Data) {
            guard payload.starts(with: Data("60".utf8)), payload.count == 2 || payload[payload.startIndex + 2] == 58 else {
                return nil
            }
            let fields = String(decoding: payload, as: UTF8.self).split(separator: ":", omittingEmptySubsequences: false)
            esc = fields.count > 1 ? String(fields[1]) : ""
            extra = fields.count > 2 ? String(fields[2]) : ""
        }

        /// The page the Windows client opens. HTTPS reaches the same page.
        public func pageURL(language: String, clientVersion: String) -> URL? {
            func value(_ text: String) -> String {
                // esc is Base64: a raw "+" reaches ASP.NET as a space and "=" or "&"
                // split the query, so the page answers for a different esc and the ID
                // server asks again (#31). Encode everything but unreserved characters.
                let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
                return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            }
            return URL(string: "https://www.ultraviewer.net/api/enter_captcha.aspx?lang=\(value(language))"
                + "&version=\(value(clientVersion))&extra=\(value(extra))&esc=\(value(esc))")
        }
    }

    static let pageMarker = "//captcha_correct::"

    /// The answer the page left in its HTML, read like ManualGetCaptchaCorrectResponse.
    /// The page's own script can hold the marker as a template
    /// (`"//captcha_correct::" + a + "::" + b + "||"`) before anything is
    /// answered; such code is skipped so it is never sent as the answer, which
    /// made the ID server ask again in a loop.
    public static func answer(inPage html: String) -> String? {
        var searchStart = html.startIndex
        while let marker = html.range(of: pageMarker, range: searchStart..<html.endIndex) {
            searchStart = marker.upperBound
            var rest = String(html[marker.upperBound...])
            guard let end = rest.range(of: "||") else { continue }
            rest = String(rest[..<end.lowerBound])
            let parts = rest.components(separatedBy: "::")
            guard parts.count == 2 else { continue }
            let first = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let second = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard isPlainValue(first), isPlainValue(second), let answer = validAnswer(second) else { continue }
            return answer
        }
        return nil
    }

    /// A value the page wrote, not script source around one.
    private static func isPlainValue(_ text: String) -> Bool {
        !text.contains { $0.isWhitespace || "\"'`()[]{};<>\\".contains($0) }
    }

    /// The second callback argument, if registration can carry it as field 27.
    public static func validAnswer(_ text: String) -> String? {
        guard !text.isEmpty, text.utf8.count <= 4096,
              text.utf8.allSatisfy({ (32...126).contains($0) && $0 != 58 }) else { return nil }
        return text
    }
}
