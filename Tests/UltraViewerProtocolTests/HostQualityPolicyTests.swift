import Foundation
import Testing
@testable import UltraViewerProtocol

@Test func hostQualityPolicyParsesOnlyTheQualityCommand() {
    #expect(HostQualityPolicy.parse(Data("31|||45".utf8)) == 45)
    #expect(HostQualityPolicy.parse(Data("31|||0".utf8)) == 0)
    #expect(HostQualityPolicy.parse(Data("31|||100".utf8)) == 100)
    // Out-of-range values clamp; malformed commands are ignored (nil).
    #expect(HostQualityPolicy.parse(Data("31|||200".utf8)) == 100)
    #expect(HostQualityPolicy.parse(Data("31|||".utf8)) == nil)
    #expect(HostQualityPolicy.parse(Data("31|||-5".utf8)) == nil)
    #expect(HostQualityPolicy.parse(Data("31|||4x".utf8)) == nil)
    #expect(HostQualityPolicy.parse(Data("31|||12345".utf8)) == nil)
    #expect(HostQualityPolicy.parse(Data("32|||2".utf8)) == nil)
    #expect(HostQualityPolicy.parse(Data("8|||512|||1|||1".utf8)) == nil)
}
