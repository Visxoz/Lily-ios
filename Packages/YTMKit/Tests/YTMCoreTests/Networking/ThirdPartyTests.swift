import Foundation
import Testing
@testable import YTMCore

@Suite(.serialized, .timeLimit(.minutes(1))) struct ThirdPartyTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<ThirdPartyTests>.session
    private var requests: Int { Self.stub.seenRequests.withLock { $0.count } }

    private func reset(_ replies: [(Int, [String: String])]) {
        Self.stub.reset(replies.map { .init(status: $0.0, headers: $0.1, body: Data("{}".utf8)) })
    }

    private func ask(_ thirdParty: ThirdParty, _ address: String) async throws {
        let url = try #require(URL(string: address))
        _ = try await thirdParty.data(for: URLRequest(url: url), session: session)
    }

    private func response(_ status: Int, _ retryAfter: String? = nil) throws -> HTTPURLResponse {
        let url = try #require(URL(string: "https://lrclib.net/api/get"))
        return try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: retryAfter.map { ["Retry-After": $0] }))
    }

    @Test func leavesABusyHostAloneWithoutAskingIt() async throws {
        reset([(429, ["Retry-After": "120"]), (503, [:]), (200, [:])])
        let thirdParty = ThirdParty()
        await #expect(throws: YTMError(status: 429)) { try await ask(thirdParty, "https://lrclib.net/api/get") }
        await #expect(throws: YTMError(status: 429)) { try await ask(thirdParty, "https://lrclib.net/api/search") }
        #expect(requests == 1, "on hold, so not asked")
        #expect(thirdParty.isHeld("lrclib.net"))
        // Another host is still asked, a 503 naming no time holds nothing
        await #expect(throws: YTMError(status: 503)) { try await ask(thirdParty, "https://lrc.red/api/v1") }
        try await ask(thirdParty, "https://lrc.red/api/v1")
        #expect(requests == 3)
    }

    @Test func aClipDownloadHoldsABusyHostAndLeavesItAlone() async throws {
        reset([(429, [:])])
        let thirdParty = ThirdParty()
        let clip = URLRequest(url: try #require(URL(string: "https://resources.tidal.com/videos/clip.mp4")))
        await #expect(throws: YTMError(status: 429)) { try await thirdParty.download(for: clip, session: session) }
        #expect(thirdParty.isHeld("resources.tidal.com"))
        await #expect(throws: YTMError(status: 429)) { try await thirdParty.download(for: clip, session: session) }
        #expect(requests == 1, "on hold, so not asked")
    }

    @Test func chunksStreamsDataAndHonoursBusyHolds() async throws {
        reset([(200, [:]), (429, ["Retry-After": "90"])])
        let thirdParty = ThirdParty()
        let request = URLRequest(url: try #require(URL(string: "https://lyrics.api.dacubeking.com/v2/lyrics")))

        var received = Data()
        for try await chunk in try await thirdParty.chunks(for: request, session: session) {
            received += chunk
        }
        #expect(received == Data("{}".utf8))

        await #expect(throws: YTMError(status: 429)) {
            _ = try await thirdParty.chunks(for: request, session: session)
        }
        #expect(thirdParty.isHeld("lyrics.api.dacubeking.com"))
        await #expect(throws: YTMError(status: 429)) {
            _ = try await thirdParty.chunks(for: request, session: session)
        }
        #expect(requests == 2, "third call blocked by hold")
    }

    @Test func aHoldOnlyLengthens() throws {
        let thirdParty = ThirdParty()
        let start = ContinuousClock.now
        thirdParty.note(try response(503, "120"), from: "lrc.red", at: start)
        thirdParty.note(try response(503, "1"), from: "lrc.red", at: start)
        #expect(thirdParty.isHeld("lrc.red", at: start + .seconds(60)))
        #expect(!thirdParty.isHeld("lrc.red", at: start + .seconds(121)), "and then ends")
        #expect(!thirdParty.isHeld("lrclib.net", at: start))
    }

    @Test func joinsOnlyTheSameRequest() throws {
        var request = URLRequest(url: try #require(URL(string: "https://lyrics.api.dacubeking.com/v2/lyrics")))
        request.httpMethod = "POST"
        request.httpBody = Data("song=Alpha".utf8)
        var other = request
        #expect(ThirdParty.Request(request, on: session) == ThirdParty.Request(other, on: session))
        other.httpBody = Data("song=Beta".utf8)
        #expect(ThirdParty.Request(request, on: session) != ThirdParty.Request(other, on: session), "another body")
        other = request
        other.setValue("Bearer b", forHTTPHeaderField: "Authorization")
        #expect(ThirdParty.Request(request, on: session) != ThirdParty.Request(other, on: session), "another's credentials")
        let original = ThirdParty.Request(request, on: session)
        let flags: [WritableKeyPath<URLRequest, Bool>] = [\.allowsCellularAccess, \.allowsExpensiveNetworkAccess, \.allowsConstrainedNetworkAccess]
        for flag in flags {
            other = request
            other[keyPath: flag].toggle()
            #expect(original != ThirdParty.Request(other, on: session))
        }
        other = request
        other.cachePolicy = .reloadIgnoringLocalCacheData
        #expect(original != ThirdParty.Request(other, on: session))
        other = request
        other.timeoutInterval = 2
        #expect(original != ThirdParty.Request(other, on: session))
    }

    @Test func holdsForRetryAfterWithinACap() throws {
        // The HTTP spec's example date
        let now = Date(timeIntervalSince1970: 784_111_777)
        func hold(_ status: Int, _ retryAfter: String? = nil) throws -> Duration? {
            ThirdParty.hold(after: try response(status, retryAfter), now: now)
        }
        #expect(try hold(429, "120") == Duration.seconds(120))
        #expect(try hold(503, "Sun, 06 Nov 1994 08:51:07 GMT") == Duration.seconds(90))
        #expect(try hold(429, "86400") == ThirdParty.longestHold, "a day is cut to the cap")
        #expect(try hold(503, "86400") == ThirdParty.longestHold)
        #expect(try hold(503, "1e300") == ThirdParty.longestHold)
        #expect(try hold(503, "NaN") == nil)
        // A 429 holds for at least the default, whatever it gives
        for retryAfter in [nil, "10", "0", "-5", "soon", "Sun, 06 Nov 1994 08:00:00 GMT"] {
            #expect(try hold(429, retryAfter) == ThirdParty.defaultHold, "\(retryAfter ?? "none")")
        }
        // A 503 only for a time to come
        for retryAfter in [nil, "0", "-5", "soon", "Sun, 06 Nov 1994 08:00:00 GMT"] {
            #expect(try hold(503, retryAfter) == nil, "\(retryAfter ?? "none")")
        }
        #expect(try hold(500, "120") == nil)
    }
}
