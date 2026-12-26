import Foundation
import Synchronization
import Testing
@testable import YTMCore

// Unchecked Sendable, only moved across threads under ChunkStub.pendingError's Mutex
private struct HeldChunkError: @unchecked Sendable {
    let stub: ChunkStub
    let error: URLError
}

private final class ChunkStub: URLProtocol {
    enum Mode: Sendable {
        case chunks(status: Int, headers: [String: String], parts: [Data], errorAfter: URLError? = nil)
        case holdAfterFirst(Data)
        case failImmediately(URLError)
    }

    static let modes = Mutex<[Mode]>([])
    static let stopped = Mutex(0)
    static let held = Mutex(0)
    static let pendingError = Mutex<HeldChunkError?>(nil)

    static func reset(_ modes: [Mode]) {
        self.modes.withLock { $0 = modes }
        stopped.withLock { $0 = 0 }
        held.withLock { $0 = 0 }
        pendingError.withLock { $0 = nil }
    }

    static func triggerError() {
        let held = pendingError.withLock { current -> HeldChunkError? in
            let copy = current
            current = nil
            return copy
        }
        if let held {
            held.stub.client?.urlProtocol(held.stub, didFailWithError: held.error)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func stopLoading() {
        Self.stopped.withLock { $0 += 1 }
    }

    override func startLoading() {
        let mode = Self.modes.withLock { $0.isEmpty ? Mode.chunks(status: 500, headers: [:], parts: []) : $0.removeFirst() }
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        switch mode {
        case .failImmediately(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .holdAfterFirst(let first):
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/octet-stream"]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: first)
            Self.held.withLock { $0 += 1 }
        case .chunks(let status, let headers, let parts, let errorAfter):
            var allHeaders = headers
            if allHeaders["Content-Type"] == nil { allHeaders["Content-Type"] = "application/octet-stream" }
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: allHeaders) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for part in parts {
                client?.urlProtocol(self, didLoad: part)
            }
            if let errorAfter {
                Self.pendingError.withLock { $0 = HeldChunkError(stub: self, error: errorAfter) }
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) struct HTTPChunkStreamTests {
    private let session = ephemeralStubSession(for: ChunkStub.self)

    @Test func streamsChunksValidatesStatusAndCancelsOnEarlyStop() async throws {
        let url = try #require(URL(string: "https://lyrics.api.dacubeking.com/v2/lyrics"))
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data("first-".utf8), Data("second".utf8)]),
            .chunks(status: 429, headers: ["Retry-After": "60"], parts: []),
            .failImmediately(URLError(.timedOut)),
            .chunks(status: 200, headers: [:], parts: [Data("partial".utf8)], errorAfter: URLError(.networkConnectionLost)),
            .holdAfterFirst(Data("hello".utf8)),
        ])

        var parts: [Data] = []
        for try await chunk in try await HTTP.chunks(for: URLRequest(url: url), session: session) {
            parts.append(chunk)
        }
        #expect(!parts.isEmpty && parts.reduce(Data(), +) == Data("first-second".utf8))

        let seenStatus = Mutex(0)
        await #expect(throws: YTMError(status: 429)) {
            _ = try await HTTP.chunks(for: URLRequest(url: url), session: session) { response in
                seenStatus.withLock { $0 = response.statusCode }
            }
        }
        #expect(seenStatus.withLock(\.self) == 429)

        await #expect(throws: YTMError.self) {
            _ = try await HTTP.chunks(for: URLRequest(url: url), session: session)
        }

        let midStream = try await HTTP.chunks(for: URLRequest(url: url), session: session)
        var gotPartial = Data()
        await #expect(throws: YTMError.self) {
            for try await chunk in midStream {
                gotPartial += chunk
                ChunkStub.triggerError()
            }
        }
        #expect(gotPartial == Data("partial".utf8))

        // Breaking out of the stream early cancels the underlying URLSessionDataTask
        let beforeStops = ChunkStub.stopped.withLock(\.self)
        do {
            let stream = try await HTTP.chunks(for: URLRequest(url: url), session: session)
            for try await chunk in stream {
                #expect(chunk == Data("hello".utf8))
                break
            }
        }
        #expect(await DiscordTestHarness.waitUntil { ChunkStub.stopped.withLock(\.self) > beforeStops })

        let blocked = try #require(URL(string: "https://example.com/stream"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.chunks(for: URLRequest(url: blocked), session: session)
        }

        let githubFile = try #require(URL(string: "https://raw.githubusercontent.com/org/repo/main/a.txt"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.chunks(for: URLRequest(url: githubFile), session: session)
        }
    }

    @Test func aFastProducerCannotBufferPastTheMetadataLimit() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/")))
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data("ab".utf8), Data("cdefgh".utf8)]),
            .chunks(status: 200, headers: [:], parts: [Data("abcd".utf8)]),
        ])
        let stream = try await HTTP.chunks(for: request, session: session, limit: 4)
        var prefix = Data()
        await #expect(throws: YTMError(status: 413)) {
            for try await chunk in stream { prefix.append(chunk) }
        }
        #expect(prefix == Data("abcd".utf8))
        var exact = Data()
        for try await chunk in try await HTTP.chunks(for: request, session: session, limit: 4) {
            exact.append(chunk)
        }
        #expect(exact == prefix)
    }

    @Test func aSecondResponseCannotRenewTheByteLimit() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/")))
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data(count: 3)]),
            .chunks(status: 200, headers: [:], parts: [Data(count: 3)]),
        ])
        let first = Mutex<URLSessionDataTask?>(nil)
        let session = session
        // URLProtocol can merge the headers, so send the second set straight to the task's delegate.
        func sendSecondResponse(policy: HTTP.BodyPolicy) async throws {
            _ = try await HTTP.boundedData(
                for: request, session: session, limit: 4, policy: policy,
                configure: { task in first.withLock { $0 = task as? URLSessionDataTask } }
            ) { response in
                guard let task = first.withLock({ $0.take() }), let delegate = task.delegate as? any URLSessionDataDelegate else { return }
                delegate.urlSession?(session, dataTask: task, didReceive: response) { disposition in
                    #expect(disposition == .cancel)
                }
            }
        }
        await #expect(throws: YTMError.unreadable) { try await sendSecondResponse(policy: .success) }
        await #expect(throws: URLError(.badServerResponse)) { try await sendSecondResponse(policy: .unredirected) }
    }

    @Test func boundedReadsStopAtOverflowWithoutWaitingForTheServerToFinish() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/bounded"))
        let request = URLRequest(url: url)
        ChunkStub.reset([
            .chunks(status: 200, headers: [:], parts: [Data([0, 1, 2])]),
            .holdAfterFirst(Data(count: 5)),
            .failImmediately(URLError(.timedOut)),
            .chunks(status: 200, headers: [:], parts: [Data(count: 3), Data(count: 2)]),
        ])
        #expect(try await HTTP.body(of: request, session: session, limit: 4) == Data([0, 1, 2]))
        #expect(try await HTTP.body(of: request, session: session, limit: 4) == nil)
        await #expect(throws: YTMError.self) { try await HTTP.body(of: request, session: session, limit: 4) }
        let configured = Mutex(false)
        await #expect(throws: YTMError(status: 413)) {
            try await HTTP.conditionalData(for: request, etag: nil, session: session, limit: 4) { task in
                configured.withLock { $0 = task.state == .suspended }
            }
        }
        let wasConfigured = configured.withLock { $0 }
        #expect(wasConfigured)
    }

    @Test func apiReadsLimitDecodedBytesAndStillReportTheHeaders() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/browse")))
        ChunkStub.reset([
            .chunks(status: 200, headers: ["Content-Length": "10"], parts: []),
            .chunks(status: 200, headers: [:], parts: [Data(count: 3), Data(count: 2)]),
            .chunks(status: 403, headers: [:], parts: [Data(count: (64 << 10) + 1)]),
            .chunks(status: 200, headers: [:], parts: [Data([1, 2]), Data([3, 4])]),
        ])
        let statuses = Mutex<[Int]>([])
        let answer: @Sendable (HTTPURLResponse) -> Void = { http in statuses.withLock { $0.append(http.statusCode) } }
        for _ in 0..<2 {
            await #expect(throws: YTMError(status: 413)) {
                try await HTTP.data(for: request, session: session, retries: 1, limit: 4, answered: answer)
            }
        }
        // Too large to check for a permission error, don't risk repeating it
        await #expect(throws: YTMError(status: 403)) {
            try await HTTP.data(for: request, session: session, retries: 1, retryDelay: { _ in .zero }, answered: answer)
        }
        let exact = try await HTTP.data(for: request, session: session, limit: 4, answered: answer)
        #expect(exact.0 == Data([1, 2, 3, 4]))
        #expect(statuses.withLock(\.self) == [200, 200, 403, 200])
    }

    @Test func apiReadsRetryTimeoutsAndIgnoreServerErrorBodies() async throws {
        let request = URLRequest(url: try #require(URL(string: "https://music.youtube.com/browse")))
        ChunkStub.reset([
            .failImmediately(URLError(.timedOut)),
            .chunks(status: 503, headers: ["Content-Length": "1024"], parts: [Data(count: 100)]),
            .chunks(status: 200, headers: [:], parts: [Data([42])]),
        ])
        var answers: [Int] = []
        let result = try await HTTP.data(
            for: request, session: session, retries: 2, limit: 1, retryDelay: { _ in .zero },
            answered: { answers.append($0.statusCode) }
        )
        #expect(result.0 == Data([42]) && answers == [503, 200])
    }

    @Test func boundedBodyEnforcesExactLimitContentLengthAndCancellation() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/bounded"))
        ChunkStub.reset([
            .chunks(status: 200, headers: ["Content-Length": "5"], parts: [Data("123".utf8), Data("45".utf8)]),
            .chunks(status: 200, headers: ["Content-Length": "10"], parts: [Data("0123456789".utf8)]),
            .holdAfterFirst(Data("part".utf8)),
        ])
        let exact = try await HTTP.body(of: URLRequest(url: url), session: session, limit: 5)
        #expect(exact == Data("12345".utf8), "exact limit succeeds")
        let headerOverflow = try await HTTP.body(of: URLRequest(url: url), session: session, limit: 5)
        #expect(headerOverflow == nil, "oversized Content-Length aborts early")

        let beforeHeld = ChunkStub.held.withLock(\.self)
        let task = Task { try await HTTP.body(of: URLRequest(url: url), session: session, limit: 100) }
        // Cancel only once the first chunk is in flight rather than racing a fixed sleep
        #expect(await DiscordTestHarness.waitUntil { ChunkStub.held.withLock(\.self) > beforeHeld })
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func hostAllowlistHandlesCaseLeadingDotsEmptyAndNonASCII() {
        let cases: [(host: String, domain: String, expected: Bool)] = [
            ("music.youtube.com", "YOUTUBE.COM", true),
            ("YOUTUBE.COM", "youtube.com", true),
            ("evilyoutube.com", "youtube.com", false),
            (".youtube.com", "youtube.com", false),
            ("..youtube.com", "youtube.com", false),
            (".café.com", "café.com", false),
            ("", "youtube.com", false),
            ("youtube.com", "", false),
            ("café.youtube.com", "youtube.com", true),
            ("CAFÉ.YOUTUBE.COM", "youtube.com", true),
            ("youtube.com", "café.com", false),
        ]
        for entry in cases {
            #expect(HostAllowlist.isHost(entry.host, within: entry.domain) == entry.expected, "\(entry.host) in \(entry.domain)")
        }
    }
}
