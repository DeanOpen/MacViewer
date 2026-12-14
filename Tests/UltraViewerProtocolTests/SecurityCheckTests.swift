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

@Test func securityCheckIgnoresTheMarkerInPageScript() {
    let template = """
    <script>function done(a, b) { document.body.innerHTML += "//captcha_correct::" + a + "::" + b + "||"; }</script>
    <p>Please Enter Captcha text to continue:</p>
    """
    #expect(UltraViewerVerification.answer(inPage: template) == nil)
    #expect(UltraViewerVerification.answer(inPage: template + "<script>\n//captcha_correct::1::Zx9-tok||\n</script>")
        == "Zx9-tok")
    #expect(UltraViewerVerification.answer(inPage: "//captcha_correct::' + a + '::' + b + '||") == nil)
}

@Test func securityCheckEscKeepsBase64Characters() throws {
    let challenge = UltraViewerVerification.Challenge(esc: "a+b/c==", extra: "x&y")
    let url = try #require(challenge.pageURL(language: "en", clientVersion: "6.6.133"))
    #expect(url.absoluteString.hasSuffix("&extra=x%26y&esc=a%2Bb%2Fc%3D%3D"))
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(items.first { $0.name == "esc" }?.value == "a+b/c==")
}
