import Foundation
import Testing
@testable import YTMAudio

/// Answers a range with the entire song in chunks that straddle the requested boundary
private final class WholeSongServer: URLProtocol {
    static let song = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8) ^ ($0 >> 16)) })

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let headers = url.lastPathComponent == "known" ? ["Content-Length": String(Self.song.count)] : [:]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.song.prefix(48_000))
        client?.urlProtocol(self, didLoad: Self.song.dropFirst(48_000))
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct ByteSourceTests {
    @Test(arguments: ["known", "unknown"])
    func limitsWholeSongAnswersBeforeTheLoaderConsumesThem(_ length: String) async throws {
        let source = HTTPByteSource { $0.protocolClasses = [WholeSongServer.self] }
        let url = try #require(URL(string: "https://example.invalid/\(length)"))
        for end in [StreamLoader.warmLength, Int64.max] {
            var received = Data()
            for try await data in source.bytes(of: url, headers: [:], range: 0..<end) { received.append(data) }
            let wanted = min(end, Int64(WholeSongServer.song.count))
            #expect(received == WholeSongServer.song.prefix(Int(wanted)))
        }
    }

    @Test func usesQueryRangeOnGooglevideoPreservingPercentEncoding() throws {
        let base = "https://rr1---sn-aa1.googlevideo.com/videoplayback?expire=1&sparams=expire%2Cei%2Cip&mn=sn-aa1%2Csn-bb2&sig=a%2Bb%3Dc%2Fd"
        let url = try #require(URL(string: base))
        let first = HTTPByteSource.request(
            for: url, headers: ["User-Agent": "test", "range": "bytes=0-10"], range: 0..<1_048_576
        )
        #expect(first.queryRanged)
        #expect(first.request.assumesHTTP3Capable)
        #expect(first.request.value(forHTTPHeaderField: "Range") == nil)
        #expect(first.request.value(forHTTPHeaderField: "User-Agent") == "test")
        #expect(first.request.url?.absoluteString == "\(base)&range=0-1048575")

        let withRange = try #require(URL(string: "\(base)&range=0-999"))
        let replaced = HTTPByteSource.request(for: withRange, headers: ["RANGE": "bytes=0-10"], range: 1_048_576..<2_097_152)
        #expect(replaced.queryRanged)
        #expect(replaced.request.value(forHTTPHeaderField: "Range") == nil)
        #expect(replaced.request.url?.absoluteString == "\(base)&range=1048576-2097151")

        let bare = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback"))
        let appended = HTTPByteSource.request(for: bare, headers: [:], range: 0..<65_536)
        #expect(appended.queryRanged)
        #expect(appended.request.url?.absoluteString == "https://rr1.googlevideo.com/videoplayback?range=0-65535")
        #expect(HTTPByteSource.queryRangedURL(bare, range: -10..<65_536) == nil)
    }

    @Test func usesRangeHeaderForOpenEndedAndOtherHosts() throws {
        let googlevideo = try #require(URL(string: "https://rr1.googlevideo.com/videoplayback?itag=251"))
        let openEnded = HTTPByteSource.request(for: googlevideo, headers: [:], range: 0..<Int64.max)
        #expect(!openEnded.queryRanged)
        #expect(openEnded.request.assumesHTTP3Capable)
        #expect(openEnded.request.url == googlevideo)
        #expect(openEnded.request.value(forHTTPHeaderField: "Range") == "bytes=0-")

        for address in [
            "http://rr1.googlevideo.com/videoplayback?a=1",
            "https://example.com/audio.webm?a=1",
            "https://evilgooglevideo.com/videoplayback?a=1",
            "https://googlevideo.com.example.com/videoplayback?a=1",
        ] {
            let url = try #require(URL(string: address))
            let other = HTTPByteSource.request(for: url, headers: [:], range: 1_024..<2_048)
            #expect(!other.queryRanged, "\(address)")
            #expect(!other.request.assumesHTTP3Capable, "\(address)")
            #expect(other.request.url == url)
            #expect(other.request.value(forHTTPHeaderField: "Range") == "bytes=1024-2047")
        }
    }

    @Test func rangeDelegateAllows200WhenQueryRangedUnlessLongerThanExpected() {
        #expect(RangeDelegate.responseError(status: 206, partial: false, queryRanged: false) == nil)
        #expect(RangeDelegate.responseError(status: 206, partial: true, queryRanged: false) == nil)
        #expect(RangeDelegate.responseError(status: 206, partial: true, queryRanged: true) == nil)
        #expect(RangeDelegate.responseError(status: 200, partial: false, queryRanged: false) == nil)
        #expect(RangeDelegate.responseError(status: 200, partial: true, queryRanged: false) == .notPartial)
        #expect(
            RangeDelegate.responseError(
                status: 200, partial: false, queryRanged: true, expectedContentLength: 4_000_000, expectedLength: 1_048_576
            ) == nil
        )
        #expect(
            RangeDelegate.responseError(
                status: 200, partial: true, queryRanged: true, expectedContentLength: 1_048_576, expectedLength: 1_048_576
            ) == nil
        )
        #expect(
            RangeDelegate.responseError(
                status: 200, partial: true, queryRanged: true, expectedContentLength: 500_000, expectedLength: 1_048_576
            ) == nil
        )
        #expect(
            RangeDelegate.responseError(
                status: 200, partial: true, queryRanged: true, expectedContentLength: -1, expectedLength: 1_048_576
            ) == nil
        )
        #expect(
            RangeDelegate.responseError(
                status: 200, partial: true, queryRanged: true, expectedContentLength: 4_000_000, expectedLength: 1_048_576
            ) == .notPartial
        )
        #expect(RangeDelegate.responseError(status: 403, partial: true, queryRanged: true) == .refused)
        #expect(RangeDelegate.responseError(status: 503, partial: false, queryRanged: true) == .status(503))
    }

    @Test func reappliesDroppedQueryRangeOnRedirectAndScopesHTTP3() throws {
        let (_, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let range: Range<Int64> = 1_048_576..<2_097_152
        let googleDelegate = RangeDelegate(
            continuation: continuation,
            partial: true,
            queryRanged: true,
            range: range,
            expectedLength: range.upperBound - range.lowerBound,
            domain: "googlevideo.com"
        )
        var dropped = URLRequest(url: try #require(URL(string: "https://rr2---sn-bb2.googlevideo.com/videoplayback?itag=251&sig=a%2Bb")))
        dropped.setValue("bytes=1048576-2097151", forHTTPHeaderField: "Range")
        let restored = try #require(googleDelegate.redirectedRequest(for: dropped))
        #expect(restored.url?.absoluteString == "https://rr2---sn-bb2.googlevideo.com/videoplayback?itag=251&sig=a%2Bb&range=1048576-2097151")
        #expect(restored.assumesHTTP3Capable)
        #expect(restored.value(forHTTPHeaderField: "Range") == nil)

        let keptURL = try #require(URL(string: "https://rr2---sn-bb2.googlevideo.com/videoplayback?itag=251&range=1048576-2097151"))
        let kept = try #require(googleDelegate.redirectedRequest(for: URLRequest(url: keptURL)))
        #expect(kept.url == keptURL)
        #expect(kept.assumesHTTP3Capable)

        let httpRedirect = URLRequest(url: try #require(URL(string: "http://rr2.googlevideo.com/videoplayback?itag=251")))
        #expect(googleDelegate.redirectedRequest(for: httpRedirect) == nil)
        let foreignRedirect = URLRequest(url: try #require(URL(string: "https://example.com/videoplayback?itag=251")))
        #expect(googleDelegate.redirectedRequest(for: foreignRedirect) == nil)

        let otherDelegate = RangeDelegate(
            continuation: continuation, partial: true, queryRanged: false, range: range, expectedLength: nil, domain: "example.com"
        )
        var otherRedirect = URLRequest(url: try #require(URL(string: "https://cdn.example.com/audio.webm")))
        otherRedirect.assumesHTTP3Capable = true
        let allowed = try #require(otherDelegate.redirectedRequest(for: otherRedirect))
        #expect(!allowed.assumesHTTP3Capable)
    }
}
