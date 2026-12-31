import Foundation
import Testing
@testable import UltraViewerProtocol
@testable import MacViewer

struct HostReconnectPolicyTests {
    private let lost = UltraViewerHostSession.Failure.relayUnavailable

    @Test("Waits longer after each failure, up to 30 seconds, and never gives up")
    func backoff() {
        var policy = HostReconnectPolicy()
        policy.registered(at: 0)
        let delays = (0..<8).map { policy.delay(after: lost, at: Double($0)) }
        #expect(delays == [2, 5, 10, 20, 30, 30, 30, 30])
    }

    @Test("A first start that fails is shown to the user instead of retried")
    func firstStart() {
        var policy = HostReconnectPolicy()
        #expect(policy.delay(after: lost, at: 0) == nil)
    }

    @Test("Only a connection that held for a minute resets the wait")
    func stability() {
        var policy = HostReconnectPolicy()
        policy.registered(at: 0)
        #expect(policy.delay(after: lost, at: 1) == 2)
        policy.registered(at: 10)
        #expect(policy.delay(after: lost, at: 12) == 5, "dropped at once: keep backing off")
        policy.registered(at: 100)
        #expect(policy.delay(after: lost, at: 161) == 2)
    }

    @Test("Retries network trouble, but not a damaged profile")
    func errors() {
        func delay(_ error: any Error) -> TimeInterval? {
            var policy = HostReconnectPolicy()
            policy.registered(at: 0)
            return policy.delay(after: error, at: 1)
        }
        #expect(delay(MacRegistrationProfile.ProfileError.networkUnavailable) == 2)
        #expect(delay(URLError(.notConnectedToInternet)) == 2)
        #expect(delay(MacRegistrationProfile.ProfileError.invalidStoredProfile) == nil)
        #expect(delay(MacRegistrationProfile.ProfileError.invalidStorageLocation) == nil)
        #expect(delay(CancellationError()) == nil)
    }

    @Test("A security check needs a person, so it is retried only every 10 minutes")
    func securityCheck() {
        var policy = HostReconnectPolicy()
        policy.registered(at: 0)
        let check = UltraViewerHostSession.Failure.verificationRequired(.init(esc: "", extra: ""))
        #expect(policy.delay(after: check, at: 1) == 600)
        #expect(policy.delay(after: lost, at: 700) == 2, "the check does not lengthen later waits")
    }
}

@MainActor
struct HostReconnectTests {
    typealias Event = UltraViewerHostSession.Event
    typealias Events = AsyncThrowingStream<Event, any Error>

    /// Plays the ID server: each start takes the next scripted outcome; after
    /// the last one the connection stays open.
    @MainActor final class Server {
        enum Outcome { case refuse, askSecurityCheck, dropAfterRegistering, stay([Event]) }
        var outcomes: [Outcome]
        private(set) var starts = 0
        private var open: [Events.Continuation] = []
        init(_ outcomes: [Outcome]) { self.outcomes = outcomes }

        func start() throws -> (password: String, events: Events) {
            starts += 1
            let outcome = outcomes.isEmpty ? .stay([]) : outcomes.removeFirst()
            let (stream, continuation) = Events.makeStream()
            switch outcome {
            case .refuse: throw UltraViewerHostSession.Failure.timedOut
            case .askSecurityCheck:
                throw UltraViewerHostSession.Failure.verificationRequired(.init(esc: "reconnect", extra: ""))
            case .dropAfterRegistering:
                continuation.yield(.registered("123456789"))
                continuation.finish(throwing: UltraViewerHostSession.Failure.relayUnavailable)
            case let .stay(events):
                continuation.yield(.registered("123456789"))
                for event in events { continuation.yield(event) }
                open.append(continuation)
            }
            return ("test-pass", stream)
        }
    }

    private func model(_ server: Server, wait: TimeInterval = 0, wake: @escaping @MainActor () async -> Void = {}) -> MacHostingModel {
        MacHostingModel(defaults: UserDefaults(suiteName: "HostReconnectTests.\(UUID())")!, displayProvider: { [] },
                        startSession: { _ in try server.start() },
                        reconnectWait: { _ in try await Task.sleep(nanoseconds: UInt64(wait * 1e9)) },
                        wakeDisplay: wake)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }

    @Test("Sharing comes back by itself after the connection is lost, even if the first tries fail")
    func reconnects() async {
        let server = Server([.dropAfterRegistering, .refuse, .refuse, .stay([])])
        let hosting = model(server)
        hosting.start()
        #expect(await eventually { server.starts == 4 && hosting.phase == .ready })
        #expect(hosting.identifier == "123456789" && hosting.password == "test-pass")
        #expect(hosting.errorMessage == nil)
        hosting.stop()
    }

    @Test("While reconnecting, sharing still counts as on and says what is happening")
    func waitingState() async {
        let server = Server([.dropAfterRegistering])
        let hosting = model(server, wait: 60)
        hosting.start()
        #expect(await eventually { hosting.status == MacHostingModel.reconnectingStatus })
        #expect(hosting.isRunning && hosting.phase != .failed)
        hosting.stop()
    }

    @Test("Pausing sharing while it waits to reconnect keeps it off")
    func stopWins() async {
        let server = Server([.dropAfterRegistering])
        let hosting = model(server, wait: 0.2)
        hosting.start()
        #expect(await eventually { hosting.status == MacHostingModel.reconnectingStatus })
        hosting.stop()
        try? await Task.sleep(nanoseconds: 400_000_000)
        #expect(server.starts == 1 && hosting.phase == .off)
    }

    @Test("A first start that fails shows the error once")
    func firstFailure() async {
        let server = Server([.refuse])
        let hosting = model(server)
        hosting.start()
        #expect(await eventually { hosting.phase == .failed })
        #expect(server.starts == 1 && hosting.errorMessage != nil)
    }

    @Test("The display is woken for a viewer who entered the right password")
    func wakesDisplay() async {
        let request = UltraViewerHostSession.IncomingRequest(id: UUID(), viewerID: "111222333", displayName: "PC",
                                                             usedMasterPassword: false)
        let server = Server([.stay([.request(request)])])
        var wakes = 0
        let hosting = model(server) { wakes += 1 }
        hosting.start()
        #expect(await eventually { hosting.phase == .awaitingApproval && wakes == 1 })
        hosting.stop()
    }

    @Test("Completing a security check asked for while reconnecting continues at once")
    func securityCheckWhileReconnecting() async {
        let server = Server([.dropAfterRegistering, .askSecurityCheck, .stay([])])
        // The first wait is short; the wait after the check would outlast the test.
        let hosting = MacHostingModel(defaults: UserDefaults(suiteName: "HostReconnectTests.\(UUID())")!,
            displayProvider: { [] }, startSession: { _ in try server.start() },
            reconnectWait: { if $0 > 60 { try await Task.sleep(nanoseconds: 60_000_000_000) } }, wakeDisplay: {})
        hosting.start()
        #expect(await eventually { SecurityCheckCenter.shared.challenge?.esc == "reconnect" })
        #expect(hosting.isRunning && hosting.errorMessage == UltraViewerVerification.message)
        SecurityCheckCenter.shared.complete(with: "tok-123_ABC")
        #expect(await eventually { hosting.phase == .ready })
        #expect(server.starts == 3 && hosting.errorMessage == nil)
        hosting.stop()
    }

    @Test("The Mac stays awake while sharing, and its screen stays on for a viewer")
    func staysAwake() {
        for phase in [MacHostingModel.Phase.registering, .ready] {
            let activity = HostPower.activity(for: phase)
            #expect(activity?.contains(.idleSystemSleepDisabled) == true)
            #expect(activity?.contains(.idleDisplaySleepDisabled) == false, "the screen may sleep until someone connects")
        }
        for phase in [MacHostingModel.Phase.awaitingApproval, .sharing] {
            #expect(HostPower.activity(for: phase)?.contains([.idleSystemSleepDisabled, .idleDisplaySleepDisabled]) == true)
        }
        for phase in [MacHostingModel.Phase.off, .failed] { #expect(HostPower.activity(for: phase) == nil) }
    }
}
