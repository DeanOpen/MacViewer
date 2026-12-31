import AppKit
import Foundation
import UltraViewerProtocol

/// The boundary between the native app and a verified UltraViewer session engine.
/// An adapter must emit `connected` only after the peer has authenticated the session.
@MainActor
protocol MacViewerSessionAdapter: AnyObject {
    var availability: SessionAvailability { get }

    func connect(
        partnerID: String,
        password: String
    ) async throws -> AsyncThrowingStream<RemoteSessionEvent, Error>

    func send(_ input: RemoteInput) async throws
    func sendChat(_ text: String) async throws
    func sendTyping(_ typing: Bool) async throws
    func sendCommand(_ message: RemoteControlCommands.Message, requiresControl: Bool) async throws
    func sendClipboard(_ text: String) async throws
    func setClipboardSharing(_ enabled: Bool) async throws
    func setComputerAudioEnabled(_ enabled: Bool) async throws
    /// Offers a file to the other computer; returns its transfer ID.
    func sendFile(_ url: URL) async throws -> String
    func acceptFile(_ transferID: String, to destination: URL) async throws
    func cancelFile(_ transferID: String) async throws
    func disconnect()
    /// Waits until the goodbye and socket close started by `disconnect()` finish.
    func waitUntilClosed() async
}

extension MacViewerSessionAdapter {
    func sendChat(_ text: String) async throws { throw NativeSessionError.unavailable("Chat is unavailable for this connection.") }
    func sendTyping(_ typing: Bool) async throws {}
    func sendCommand(_ message: RemoteControlCommands.Message, requiresControl: Bool) async throws {
        throw NativeSessionError.unavailable("This remote action is unavailable for this connection.")
    }
    func sendClipboard(_ text: String) async throws { throw NativeSessionError.unavailable("Clipboard sharing is unavailable for this connection.") }
    func setClipboardSharing(_ enabled: Bool) async throws { throw NativeSessionError.unavailable("Clipboard sharing is unavailable for this connection.") }
    func setComputerAudioEnabled(_ enabled: Bool) async throws { throw NativeSessionError.unavailable("Computer audio is unavailable for this connection.") }
    func sendFile(_ url: URL) async throws -> String { throw NativeSessionError.unavailable("File transfer is unavailable for this connection.") }
    func acceptFile(_ transferID: String, to destination: URL) async throws { throw NativeSessionError.unavailable("File transfer is unavailable for this connection.") }
    func cancelFile(_ transferID: String) async throws {}
    func waitUntilClosed() async {}
}

enum SessionAvailability: Equatable {
    case available
    case unavailable(String)

    var explanation: String? {
        if case let .unavailable(reason) = self { return reason }
        return nil
    }
}

struct RemoteSessionInfo {
    let partnerID: String
    var displayName: String?
    var allowsRemoteInput = false
    var monitors: [RemoteMonitor] = []
    var virtualLeft: Int32 = 0
    var virtualTop: Int32 = 0
    /// False when the peer's version predates the binary keyboard message form.
    var keyboardSupported = true
}

struct RemoteScreenFrame {
    let id = UUID()
    let image: CGImage
}

enum RemoteSessionEvent {
    case status(String)
    case connected(RemoteSessionInfo)
    case frame(RemoteScreenFrame)
    case inputPermissionChanged(Bool)
    case screenGeometryChanged(RemoteSessionInfo)
    case chat(String)
    case typing(Bool)
    case clipboard(String)
    case computerAudio(Data)
    case cursor(CursorMessage)
    /// Round trip to the other computer, in milliseconds.
    case latency(Double)
    /// The Windows computer offers a file; nothing is saved until it is accepted.
    case fileOffer(transferID: String, name: String, size: Int64)
    /// Bytes moved so far, in either direction.
    case fileProgress(transferID: String, bytes: Int64)
    case fileCompleted(transferID: String)
    case fileCanceled(transferID: String)
    case fileFailed(transferID: String, reason: String)
    case disconnected(String?)
}

struct RemoteModifiers: OptionSet, Sendable {
    let rawValue: UInt8
    static let shift = Self(rawValue: 1 << 0)
    static let control = Self(rawValue: 1 << 1)
    static let option = Self(rawValue: 1 << 2)
    static let command = Self(rawValue: 1 << 3)
    static let capsLock = Self(rawValue: 1 << 4)
}

enum RemoteInput: Sendable, Equatable {
    /// Coordinates are integer pixels in the most recently displayed remote frame.
    case pointerMoved(x: Int, y: Int)
    case pointerButton(button: Int, pressed: Bool, x: Int, y: Int)
    /// A complete double-click press/release at a point. The wire carries the
    /// dedicated 0x203/0x206/0x209 message; the peer synthesises the pair.
    case doubleClick(button: Int, x: Int, y: Int)
    case scroll(deltaX: Double, deltaY: Double)
    /// `keyCode` is the macOS hardware code; the adapter translates it for the peer.
    case key(keyCode: UInt16, characters: String?, pressed: Bool, modifiers: RemoteModifiers)
    /// Text committed by a macOS input method (e.g. Vietnamese Telex) that has no
    /// US key equivalent; the adapter types it on the peer as Unicode units.
    case text(String)
    case modifiers(RemoteModifiers)
    /// Release held remote keys/buttons on focus loss, control toggle, or disconnect.
    case releaseAll
}

extension RemoteInput {
    /// V (kVK_ANSI_V) pressed with Control or Command: a paste on the peer.
    var isPastePress: Bool {
        guard case let .key(code, _, pressed, modifiers) = self else { return false }
        return pressed && code == 9 && !modifiers.isDisjoint(with: [.control, .command])
    }

    /// ⌘ is sent as Control, so Mac shortcuts like ⌘C reach Windows as
    /// Ctrl+C. Control stays Control; mapping it to the Windows key would open
    /// the Start menu on every lone Control press.
    func sendingCommandAsControl() -> RemoteInput {
        switch self {
        case let .key(code, characters, pressed, modifiers):
            let mapped: UInt16 = switch code {
            case 0x37: 0x3b
            case 0x36: 0x3e
            default: code
            }
            return .key(keyCode: mapped, characters: characters, pressed: pressed,
                        modifiers: modifiers.sendingCommandAsControl())
        case let .modifiers(modifiers): return .modifiers(modifiers.sendingCommandAsControl())
        default: return self
        }
    }
}

extension RemoteModifiers {
    func sendingCommandAsControl() -> RemoteModifiers {
        guard contains(.command) else { return self }
        return subtracting(.command).union(.control)
    }
}

enum NativeSessionError: LocalizedError {
    case unavailable(String)
    case invalidPartnerID
    case partnerIDTooLong
    case missingPassword
    case endedBeforeAuthentication

    var errorDescription: String? {
        switch self {
        case let .unavailable(reason): reason
        case .invalidPartnerID: "Enter the partner ID shown in UltraViewer on the Windows computer."
        case .partnerIDTooLong: "This partner ID has too many digits. UltraViewer IDs usually have 9 digits."
        case .missingPassword: "Enter the password shown on the Windows computer."
        case .endedBeforeAuthentication: "The connection ended before the Windows computer authenticated the session."
        }
    }
}

/// Intentionally makes no network connection. Replace at the application composition
/// root only when a compatible, verified session engine has been implemented.
@MainActor
final class UnavailableUltraViewerAdapter: MacViewerSessionAdapter {
    let availability: SessionAvailability = .unavailable(
        "This build cannot connect to UltraViewer yet. Partner authentication and remote-screen streaming are not available."
    )

    func connect(partnerID: String, password: String) async throws -> AsyncThrowingStream<RemoteSessionEvent, Error> {
        throw NativeSessionError.unavailable(availability.explanation ?? "The connection engine is unavailable.")
    }

    func send(_ input: RemoteInput) async throws {
        throw NativeSessionError.unavailable("There is no connected remote session.")
    }

    func disconnect() {}
}
