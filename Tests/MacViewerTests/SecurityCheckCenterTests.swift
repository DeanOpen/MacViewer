import Testing
import UltraViewerProtocol
@testable import MacViewer

@MainActor
@Test func securityCheckCenterQueuesAndIsolatesClientAndHostProfiles() {
    let center = SecurityCheckCenter()
    let hostChallenge = UltraViewerVerification.Challenge(esc: "host-esc", extra: "1")
    let clientChallenge = UltraViewerVerification.Challenge(esc: "client-esc", extra: "2")

    var hostRetries = 0
    var clientRetries = 0

    center.present(hostChallenge, for: .host) { hostRetries += 1 }
    let attemptAfterHost = center.attempt
    #expect(center.challenge == hostChallenge)

    // Presenting the other profile must not clobber the active challenge or reload the WebView.
    center.present(clientChallenge, for: .client) { clientRetries += 1 }
    #expect(center.challenge == hostChallenge)
    #expect(center.attempt == attemptAfterHost)

    // Completing host only stores the host answer, runs host retries, and advances to the queued client check.
    center.complete(with: "host-token-123")
    #expect(center.answer(for: .host) == "host-token-123")
    #expect(center.answer(for: .client) == "")
    #expect(hostRetries == 1)
    #expect(clientRetries == 0)
    #expect(center.challenge == clientChallenge)
    #expect(center.attempt == attemptAfterHost + 1)

    // Completing client stores the client answer without overwriting the host answer.
    center.complete(with: "client-token-456")
    #expect(center.answer(for: .host) == "host-token-123")
    #expect(center.answer(for: .client) == "client-token-456")
    #expect(hostRetries == 1)
    #expect(clientRetries == 1)
    #expect(center.challenge == nil)
}

@MainActor
@Test func securityCheckCenterCoalescesRetriesPerProfileAndClearsOnCancel() {
    let center = SecurityCheckCenter()
    let clientA = UltraViewerVerification.Challenge(esc: "client-a", extra: "")
    let clientB = UltraViewerVerification.Challenge(esc: "client-b", extra: "")
    let hostChallenge = UltraViewerVerification.Challenge(esc: "host-a", extra: "")

    var clientRetries = 0
    var hostRetries = 0

    center.present(clientA, for: .client) { clientRetries += 1 }
    center.present(clientA, for: .client) { clientRetries += 1 }
    let sameAttempt = center.attempt
    center.present(hostChallenge, for: .host) { hostRetries += 1 }
    #expect(center.attempt == sameAttempt)

    // A newer challenge for the active profile updates in place and bumps attempt.
    center.present(clientB, for: .client) { clientRetries += 1 }
    #expect(center.challenge == clientB)
    #expect(center.attempt == sameAttempt + 1)

    center.cancel()
    #expect(center.challenge == nil)
    #expect(clientRetries == 0)
    #expect(hostRetries == 0)

    // Invalid answers are ignored and leave state untouched.
    center.present(hostChallenge, for: .host) { hostRetries += 1 }
    center.complete(with: "bad:token")
    #expect(center.challenge == hostChallenge)
    #expect(center.answer(for: .host) == "")
    #expect(hostRetries == 0)
}
