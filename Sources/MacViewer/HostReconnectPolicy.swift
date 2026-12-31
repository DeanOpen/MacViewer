import Foundation
import UltraViewerProtocol

/// When sharing starts again after its connection is lost. It keeps trying for
/// as long as sharing is on, because nobody may be at this Mac to press a button.
struct HostReconnectPolicy {
    static let delays: [TimeInterval] = [2, 5, 10, 20, 30]
    /// A connection that drops sooner than this keeps the longer waits, so a
    /// server that accepts and then hangs up is not contacted every 2 seconds.
    static let stableAfter: TimeInterval = 60
    /// UltraViewer's security check needs a person. Ask again now and then in
    /// case it is no longer required, without bothering the server.
    static let securityCheckDelay: TimeInterval = 600

    private var attempt = 0
    private var registeredAt: TimeInterval?
    private var hasRegistered = false

    mutating func registered(at now: TimeInterval) {
        registeredAt = now
        hasRegistered = true
    }

    /// How long to wait before the next try, or nil to stop and show the error.
    mutating func delay(after error: any Error, at now: TimeInterval) -> TimeInterval? {
        guard hasRegistered, Self.isRetryable(error) else { return nil }
        if let registeredAt, now - registeredAt >= Self.stableAfter { attempt = 0 }
        registeredAt = nil
        if case UltraViewerHostSession.Failure.verificationRequired = error { return Self.securityCheckDelay }
        defer { attempt += 1 }
        return Self.delays[min(attempt, Self.delays.count - 1)]
    }

    private static func isRetryable(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError: false
        case MacRegistrationProfile.ProfileError.invalidStoredProfile,
             MacRegistrationProfile.ProfileError.invalidStorageLocation: false
        default: true
        }
    }
}
