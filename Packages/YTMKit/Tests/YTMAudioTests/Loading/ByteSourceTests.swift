import Foundation
import Synchronization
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
        #expect(first.request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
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
        #expect(openEnded.request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")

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
        let first: Range<Int64> = 0..<1_048_576
        let later: Range<Int64> = 1_048_576..<2_097_152
        #expect(RangeDelegate.responseError(status: 206, range: first, queryRanged: false) == nil)
        #expect(RangeDelegate.responseError(status: 206, range: later, queryRanged: false) == nil)
        #expect(RangeDelegate.responseError(status: 206, range: later, queryRanged: true) == nil)
        #expect(RangeDelegate.responseError(status: 200, range: first, queryRanged: false) == nil)
        #expect(RangeDelegate.responseError(status: 200, range: later, queryRanged: false) == .notPartial)
        #expect(RangeDelegate.responseError(status: 200, range: first, queryRanged: true, expectedContentLength: 4_000_000) == nil)
        for length: Int64 in [-1, 500_000, 1_048_576] {
            #expect(RangeDelegate.responseError(status: 200, range: later, queryRanged: true, expectedContentLength: length) == nil)
        }
        #expect(RangeDelegate.responseError(status: 200, range: later, queryRanged: true, expectedContentLength: 4_000_000) == .notPartial)
        #expect(RangeDelegate.responseError(status: 403, range: later, queryRanged: true) == .refused)
        #expect(RangeDelegate.responseError(status: 503, range: first, queryRanged: true) == .status(503))
    }

    @Test func checksTheOffsetAndSizeOfAPartialReply() {
        func error(_ field: String, length: Int64 = 50) -> ByteSourceError? {
            RangeDelegate.responseError(
                status: 206, range: 100..<200, queryRanged: false, expectedContentLength: length, contentRange: field
            )
        }
        #expect(error("bytes 100-149/200") == nil)
        #expect(error("BYTES 100-149/*") == nil)
        #expect(error("bytes 100-199/202", length: -1) == nil)
        for answer in ["bytes 0-49/200", "bytes 100-199/200", "bytes 100-149/149", "bytes */0", "bytes 100-90/200", ""] {
            #expect(error(answer) == .notPartial)
        }
    }

    @Test func reappliesDroppedQueryRangeOnRedirectAndScopesHTTP3() throws {
        let (_, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let range: Range<Int64> = 1_048_576..<2_097_152
        let googleDelegate = RangeDelegate(
            continuation: continuation,
            queryRanged: true,
            range: range,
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

        let changedURL = try #require(URL(string: "https://rr2.googlevideo.com/videoplayback?range=0-1&key=%2b+%3D&ra%6Ege=2-3#tail"))
        let changed = try #require(googleDelegate.redirectedRequest(for: URLRequest(url: changedURL)))
        #expect(changed.url?.absoluteString == "https://rr2.googlevideo.com/videoplayback?key=%2b+%3D&range=1048576-2097151#tail")

        let httpRedirect = URLRequest(url: try #require(URL(string: "http://rr2.googlevideo.com/videoplayback?itag=251")))
        #expect(googleDelegate.redirectedRequest(for: httpRedirect) == nil)
        let foreignRedirect = URLRequest(url: try #require(URL(string: "https://example.com/videoplayback?itag=251")))
        #expect(googleDelegate.redirectedRequest(for: foreignRedirect) == nil)
        for host in ["user@cdn.googlevideo.com", "cdn.googlevideo.com:8443"] {
            let url = try #require(URL(string: "https://\(host)/audio"))
            #expect(googleDelegate.redirectedRequest(for: URLRequest(url: url)) == nil)
        }

        let otherDelegate = RangeDelegate(
            continuation: continuation, queryRanged: false, range: range, domain: "example.com"
        )
        var otherRedirect = URLRequest(url: try #require(URL(string: "https://cdn.example.com/audio.webm")))
        otherRedirect.assumesHTTP3Capable = true
        let allowed = try #require(otherDelegate.redirectedRequest(for: otherRedirect))
        #expect(!allowed.assumesHTTP3Capable)
        #expect(allowed.value(forHTTPHeaderField: "Range") == "bytes=1048576-2097151")
    }

    @Test func holdsAPinnedFileToWhatWasChecked() async throws {
        let head = Data("fLaC".utf8) + Data(repeating: 7, count: 38)
        // As the player's own rule, which takes any public name
        let pinned = AudioItem.Pinned(admits: { $0.host() != "localhost" }, head: head, total: 1_000, reachable: { true }, admitsAddress: nil)
        func refusal(_ status: Int = 206, range: Range<Int64> = 0..<100, header: String?, length: Int64 = -1, encoding: String? = nil)
            -> ByteSourceError?
        {
            RangeDelegate.responseError(
                status: status, range: range, queryRanged: false, expectedContentLength: length, contentRange: header, pinned: pinned,
                encoding: encoding
            )
        }
        #expect(refusal(header: "bytes 0-99/1000", length: 100) == nil)
        #expect(refusal(range: 900..<Int64.max, header: "bytes 900-999/1000", length: 100) == nil, "the rest of the file")
        #expect(refusal(header: "bytes 0-99/1000") == .notTheFile, "no length, so a body that ends short could pass as progress")
        #expect(refusal(header: "bytes 0-99/1001") == .notTheFile, "the length changed")
        #expect(refusal(header: "bytes 0-99/*") == .notTheFile)
        #expect(refusal(header: "bytes 0-49/1000") == .notTheFile, "less than asked")
        #expect(refusal(header: "bytes 1-100/1000") == .notTheFile, "another slice")
        #expect(refusal(header: "bytes 0-99/1000", length: 50) == .notTheFile, "a body that isn't the slice")
        #expect(refusal(header: nil) == .notTheFile)
        #expect(refusal(200, header: nil, length: 1_000) == .notTheFile, "the whole file for a range")
        #expect(refusal(header: "bytes 0-99/1000", encoding: "gzip") == .notTheFile)
        #expect(refusal(header: "bytes 0-99/1000", length: 100, encoding: "identity") == nil)
        #expect(refusal(403, header: nil) == .refused)
        #expect(refusal(503, header: nil) == .status(503), "a server's trouble is retried as for any stream")
        #expect(refusal(429, header: nil) == .status(429))
        #expect(RangeDelegate.agrees(head.prefix(10), at: 0, with: head) && RangeDelegate.agrees(Data([1]), at: 42, with: head))
        #expect(RangeDelegate.agrees(head.dropFirst(40) + Data([9, 9]), at: 40, with: head), "only the overlap counts")
        #expect(!RangeDelegate.agrees(Data("fLaD".utf8), at: 0, with: head))

        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let delegate = RangeDelegate(
            continuation: continuation, queryRanged: false, range: 0..<1_000, domain: "a.r2.cloudflarestorage.com", pinned: pinned
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try #require(URL(string: "https://a.r2.cloudflarestorage.com/x")))
        delegate.urlSession(session, dataTask: task, didReceive: head.prefix(20))
        delegate.urlSession(session, dataTask: task, didReceive: Data(repeating: 8, count: 30))
        var passed = Data()
        await #expect(throws: ByteSourceError.notTheFile) {
            for try await chunk in stream { passed.append(chunk) }
        }
        #expect(passed == head.prefix(20), "nothing of another file passes")
        #expect(delegate.redirectedRequest(for: URLRequest(url: try #require(URL(string: "https://a.r2.cloudflarestorage.com/y")))) != nil)
        for address in ["https://b.r2.cloudflarestorage.com/y", "https://x.a.r2.cloudflarestorage.com/y", "http://a.r2.cloudflarestorage.com/y"] {
            let target = try #require(URL(string: address))
            #expect(delegate.redirectedRequest(for: URLRequest(url: target)) == nil, "\(address)")
        }

        let (short, ending) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let cut = RangeDelegate(continuation: ending, queryRanged: false, range: 0..<100, domain: "a.r2.cloudflarestorage.com", pinned: pinned)
        cut.urlSession(session, dataTask: task, didReceive: head)
        cut.urlSession(session, task: task, didCompleteWithError: nil)
        await #expect(throws: URLError.self, "a range that ends short broke off") {
            for try await _ in short {}
        }

        // The last piece waits for the task to end, where the address verdict lands, so leaving early drops it
        let (held, holding) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let whole = RangeDelegate(continuation: holding, queryRanged: false, range: 0..<100, domain: "a.r2.cloudflarestorage.com", pinned: pinned)
        let url = try #require(URL(string: "https://a.r2.cloudflarestorage.com/x"))
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-99/1000", "Content-Length": "100"])
        whole.urlSession(session, dataTask: task, didReceive: try #require(response)) { #expect($0 == .allow) }
        whole.urlSession(session, dataTask: task, didReceive: head + Data(repeating: 7, count: 18))
        whole.urlSession(session, dataTask: task, didReceive: Data(repeating: 7, count: 40))
        whole.cancel()
        whole.urlSession(session, task: task, didCompleteWithError: nil)
        var arrived = 0
        for try await chunk in held { arrived += chunk.count }
        #expect(arrived == 60)
    }

    @Test func passesColdChunksStraightThroughThenCoalescesWarmChunksAndFlushesTail() async throws {
        let payload = Data((0..<210_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ ($0 >> 7)) })
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let url = try #require(URL(string: "https://example.invalid/audio"))
        let delegate = RangeDelegate(
            continuation: continuation, queryRanged: false, range: 0..<Int64(payload.count), domain: "example.invalid"
        )
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: url)
        let piece = 8_192
        var offset = 0
        while offset < payload.count {
            let end = min(offset + piece, payload.count)
            delegate.urlSession(session, dataTask: task, didReceive: payload.subdata(in: offset..<end))
            offset = end
        }
        delegate.urlSession(session, task: task, didCompleteWithError: nil)

        var sizes: [Int] = []
        var received = Data()
        for try await chunk in stream {
            sizes.append(chunk.count)
            received.append(chunk)
        }
        #expect(received == payload, "byte-for-byte identical")
        // First 64 KiB arrives as 8 cold 8 KiB chunks with zero extra buffering
        #expect(Array(sizes.prefix(8)) == Array(repeating: piece, count: 8))
        // Warm chunks coalesce to 64 KiB, with the 13,392-byte tail flushed on completion
        #expect(Array(sizes.dropFirst(8)) == [65_536, 65_536, payload.count - 3 * 65_536])

        // Failing mid-buffer flushes any buffered remainder before finishing with the error
        let (erroredStream, erroredContinuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let failing = RangeDelegate(
            continuation: erroredContinuation, queryRanged: false, range: 0..<Int64(payload.count), domain: "example.invalid"
        )
        failing.urlSession(session, dataTask: task, didReceive: payload.prefix(65_536))
        failing.urlSession(session, dataTask: task, didReceive: payload.subdata(in: 65_536..<(65_536 + 12_000)))
        failing.urlSession(session, task: task, didCompleteWithError: URLError(.networkConnectionLost))
        var erroredBytes = Data()
        var caught: URLError.Code?
        do {
            for try await chunk in erroredStream { erroredBytes.append(chunk) }
        } catch let error as URLError {
            caught = error.code
        }
        #expect(caught == .networkConnectionLost)
        #expect(erroredBytes == payload.prefix(65_536 + 12_000))

        // Cancelling mid-buffer discards buffered state and ignores later callbacks cleanly
        let (cancelledStream, cancelledContinuation) = AsyncThrowingStream.makeStream(of: Data.self)
        let cancelling = RangeDelegate(
            continuation: cancelledContinuation, queryRanged: false, range: 0..<Int64(payload.count), domain: "example.invalid"
        )
        cancelling.urlSession(session, dataTask: task, didReceive: payload.prefix(65_536))
        cancelling.urlSession(session, dataTask: task, didReceive: payload.subdata(in: 65_536..<(65_536 + 12_000)))
        cancelling.cancel()
        cancelling.urlSession(session, dataTask: task, didReceive: payload.subdata(in: (65_536 + 12_000)..<(65_536 + 80_000)))
        cancelling.urlSession(session, task: task, didCompleteWithError: nil)
        var cancelledBytes = Data()
        for try await chunk in cancelledStream { cancelledBytes.append(chunk) }
        #expect(cancelledBytes == payload.prefix(65_536))
    }

    @Test func reportsStrippedBaseURLOnAllowedRedirectOnly() throws {
        let (_, continuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let seen = Mutex<[URL]>([])
        let delegate = RangeDelegate(
            continuation: continuation,
            queryRanged: true,
            range: 0..<1_048_576,
            domain: "googlevideo.com"
        ) { target in
            seen.withLock { $0.append(target) }
        }
        let target = try #require(URL(string: "https://rr2---sn-bb2.googlevideo.com/videoplayback?itag=251&sig=a%2Bb&range=0-1048575&cms_redirect=yes"))
        #expect(delegate.redirectedRequest(for: URLRequest(url: target)) != nil)
        let reported = seen.withLock(\.self).map(\.absoluteString)
        #expect(
            reported == ["https://rr2---sn-bb2.googlevideo.com/videoplayback?itag=251&sig=a%2Bb&cms_redirect=yes"],
            "range query stripped while keeping signed encoding"
        )

        let foreign = try #require(URL(string: "https://example.com/videoplayback?itag=251"))
        #expect(delegate.redirectedRequest(for: URLRequest(url: foreign)) == nil)
        let reportedCount = seen.withLock(\.self).count
        #expect(reportedCount == 1, "rejected redirect is never reported")

        let onlyRange = try #require(URL(string: "https://rr2.googlevideo.com/videoplayback?range=0-10"))
        #expect(HTTPByteSource.strippingRangeQuery(onlyRange)?.absoluteString == "https://rr2.googlevideo.com/videoplayback")
    }
}
