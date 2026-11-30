import Foundation
import Testing
@testable import UltraViewerProtocol

@Test func securityCheckCommandFieldsBecomeThePageQuery() throws {
    let challenge = try #require(UltraViewerVerification.Challenge(command: Data("60:Ab12:x9 z".utf8)))
    #expect(challenge == .init(esc: "Ab12", extra: "x9 z"))
    let url = try #require(challenge.pageURL(language: "vi", clientVersion: "6.6.133"))
    #expect(url.absoluteString
        == "https://www.ultraviewer.net/api/enter_captcha.aspx?lang=vi&version=6.6.133&extra=x9%20z&esc=Ab12")
}

@Test func securityCheckCommandWithoutFieldsStillCounts() {
    #expect(UltraViewerVerification.Challenge(command: Data("60".utf8)) == .init(esc: "", extra: ""))
    #expect(UltraViewerVerification.Challenge(command: Data("60:".utf8)) == .init(esc: "", extra: ""))
    #expect(UltraViewerVerification.Challenge(command: Data("600:1".utf8)) == nil)
    #expect(UltraViewerVerification.Challenge(command: Data("3:60".utf8)) == nil)
}

@Test func securityCheckAnswerIsReadFromThePage() {
    let page = "<script>\n//captcha_correct:: first :: tok-123_ABC ||more\n</script>"
    #expect(UltraViewerVerification.answer(inPage: page) == "tok-123_ABC")
    #expect(UltraViewerVerification.answer(inPage: "//captcha_correct::only") == nil)
    #expect(UltraViewerVerification.answer(inPage: "<html>no answer</html>") == nil)
}

@Test func securityCheckAnswerMustFitTheRegistrationField() {
    #expect(UltraViewerVerification.validAnswer("abc") == "abc")
    #expect(UltraViewerVerification.validAnswer("") == nil)
    #expect(UltraViewerVerification.validAnswer("a:b") == nil)
    #expect(UltraViewerVerification.validAnswer("é") == nil)
}
