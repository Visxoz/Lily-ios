import Foundation
import Testing
@testable import YTMCore

@Suite struct SelfTestTests {
    @Test func listsEachPlainClientBetweenNetworkAndTheRest() {
        let clients = ClientProfile.plainStreamClients.map { SelfTest.client($0.name) }
        let expected: [SelfTest] = [.network] + clients + [.premiumPlayer, .lyricsHub]
        #expect(SelfTest.all == expected)
    }

    @Test func failuresNeverCarryASystemErrorsText() throws {
        let refused = SelfTest.failure(YTMError(status: 403))
        #expect(!refused.passed)
        #expect(refused.words == YTMError(status: 403).message)
        #expect(refused.detail == "http 403")

        let stream = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?sig=secret"))
        let url = URLError(.badServerResponse, userInfo: [NSURLErrorFailingURLErrorKey: stream])
        let raw = SelfTest.failure(url)
        #expect(!raw.words.contains("googlevideo") && !raw.detail.contains("googlevideo"), "a URL in the report")
    }
}
