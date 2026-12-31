import Testing
@testable import MacViewer

@Test func securityCheckStopsAfterRepeatedAnswers() {
    var limit = SecurityCheckRetryLimit()
    for _ in 0..<SecurityCheckRetryLimit.maxAnswers {
        let again = limit.allowsAnother()
        #expect(again)
        limit.answered()
    }
    let refused = !limit.allowsAnother()
    #expect(refused)
    // The next attempt by the user starts a new round.
    let restarted = limit.allowsAnother()
    #expect(restarted)
}

@Test func securityCheckLimitStartsOverOnceThrough() {
    var limit = SecurityCheckRetryLimit()
    limit.answered(); limit.answered(); limit.passed()
    let allowed = limit.allowsAnother()
    #expect(allowed)
}
