import Foundation
import Testing
@testable import WaypointCore

private let browserTicket="US-0123456789abcdef0123456789abcdef-123"
@Test func browserReturnAcceptsOnlyExactLocalGameReturn() throws {
    #expect(BrowserLoginReturn.parse("http://localhost:0/?ST=\(browserTicket)&flowTrackingId=")?.value == browserTicket)
    for url in ["https://localhost:0/?ST=\(browserTicket)", "http://example.invalid:0/?ST=\(browserTicket)",
                "http://localhost:43871/?ST=\(browserTicket)", "http://localhost:0/other?ST=\(browserTicket)",
                "http://localhost:0//?ST=\(browserTicket)", "http://localhost:0/%2F?ST=\(browserTicket)",
                "http://user@localhost:0/?ST=\(browserTicket)", "http://localhost:0/?ST=\(browserTicket)#fragment",
                "http://localhost:0/?ST=\(browserTicket)&ST=\(browserTicket)", "http://localhost:0/?ST=invalid",
                "http://localhost/?ST=\(browserTicket)", "http://localhost:0/?ST=\(browserTicket)&extra=" + String(repeating: "a", count: 8192)] {
        #expect(BrowserLoginReturn.parse(url) == nil)
        let callback = try #require(URL(string: url))
        #expect(BattleNetLogin.token(fromCallback: callback) == nil)
    }
    #expect(BrowserLoginReturn.parse(String(repeating:"a",count:8193)) == nil)
}
@Test func browserReturnPreservesOwnerBindingAndNumericBounds() {
    let url="http://localhost:0/?ST=\(browserTicket)"
    #expect(BrowserLoginReturn.parse(url,expectedOwner:"123") != nil)
    #expect(BrowserLoginReturn.parse(url,expectedOwner:"456") == nil)
    #expect(BrowserLoginReturn.parse(url.replacingOccurrences(of:"-123",with:"-0")) == nil)
    #expect(BrowserLoginReturn.parse(url.replacingOccurrences(of:"-123",with:"-18446744073709551616")) == nil)
}

@Test func browserLoginUsesOnlySupportedWoWLoginURLs() {
    for region in Region.allCases {
        let wow = BattleNetLogin.url(codename: "WoW", region: region)
        let other = BattleNetLogin.url(codename: "WTCG", region: region)
        let expected: Region? = region == .us || region == .eu ? region : nil
        #expect(BrowserLoginReturn.region(for: wow) == expected)
        #expect(BrowserLoginReturn.region(for: other) == nil)
    }
}
