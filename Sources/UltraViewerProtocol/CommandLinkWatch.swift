/// Notices a connection to the ID server that died without an error. When the
/// network drops, writes keep succeeding into a buffer and reads just wait, but
/// the server answers every keepalive, so missing answers give it away.
struct CommandLinkWatch {
    static let unansweredLimit = 3
    /// Only a server that has answered before can be missed.
    private var hasAnswered = false
    private var unanswered = 0

    mutating func keepaliveSent() { unanswered += 1 }

    mutating func received() {
        if unanswered > 0 { hasAnswered = true }
        unanswered = 0
    }

    var isDead: Bool { hasAnswered && unanswered >= Self.unansweredLimit }
}
