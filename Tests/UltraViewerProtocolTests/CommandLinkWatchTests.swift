import Testing
@testable import UltraViewerProtocol

struct CommandLinkWatchTests {
    @Test("Three unanswered keepalives in a row mean the connection is dead")
    func silenceAfterAnswers() {
        var watch = CommandLinkWatch()
        watch.keepaliveSent(); watch.received()
        watch.keepaliveSent(); watch.keepaliveSent()
        #expect(!watch.isDead)
        watch.keepaliveSent()
        #expect(watch.isDead)
    }

    @Test("Any reply starts the count again")
    func replyResets() {
        var watch = CommandLinkWatch()
        watch.keepaliveSent(); watch.received()
        for _ in 0..<10 { watch.keepaliveSent(); watch.keepaliveSent(); watch.received() }
        #expect(!watch.isDead)
        for _ in 0..<3 { watch.keepaliveSent() }
        #expect(watch.isDead)
    }

    @Test("A server that never answers keepalives is not mistaken for a dead one")
    func serverWithoutReplies() {
        var watch = CommandLinkWatch()
        watch.received() // The registration reply answers no keepalive.
        for _ in 0..<20 { watch.keepaliveSent() }
        #expect(!watch.isDead)
    }
}
