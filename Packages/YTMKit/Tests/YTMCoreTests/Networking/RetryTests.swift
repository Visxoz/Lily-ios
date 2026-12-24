import Foundation
import Testing
@testable import YTMCore

@Suite(.serialized) struct RetryTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<RetryTests>.session
    private var requests: Int { Self.stub.seenRequests.withLock { $0.count } }

    private func reset(_ statuses: [Int], body: String = "{}", headers: [String: String] = [:]) {
        Self.stub.reset(statuses.map { .init(status: $0, headers: headers, body: Data(body.utf8)) })
    }

    private func ask(_ statuses: [Int], retries: Int, body: String = "{}", refusals: Refusals? = nil) async throws {
        reset(statuses, body: body)
        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        // Zero retry delay keeps retry-flow tests instant while `retriesAsRustypipeDoes` covers `HTTP.retryDelay` directly
        _ = try await HTTP.data(
            for: URLRequest(url: url), session: session, retries: retries, refusals: refusals, retryDelay: { _ in .zero }
        )
    }

    @Test func aServerAskingForALongPauseGetsNoEarlyRetry() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        for status in [429, 503] {
            reset([status], headers: ["Retry-After": "120"])
            await #expect(throws: YTMError(status: status)) {
                try await HTTP.data(for: URLRequest(url: url), session: session, retries: 2, retryDelay: { _ in .zero })
            }
            #expect(requests == 1)
        }
    }

    @Test func aShortRetryAfterIsAMinimumWait() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        reset([503, 200], headers: ["Retry-After": "0.025"])
        let start = ContinuousClock.now
        let result = try await HTTP.data(for: URLRequest(url: url), session: session, retries: 1, retryDelay: { _ in .zero })
        #expect(start.duration(to: .now) >= .milliseconds(25))
        #expect(result.1.statusCode == 200)
        #expect(requests == 2)
    }

    @Test func cancellationDuringSigningSendsNothing() async throws {
        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        reset([])
        let signing = CallGate()
        let work = Task {
            try await HTTP.data(for: URLRequest(url: url), session: session, sign: { _ in await signing.enter() })
        }
        await signing.waitUntilEntered()
        work.cancel()
        await signing.open()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(requests == 0)
    }

    @Test func signsEachAttemptAndSeesEveryAnswer() async throws {
        reset([403, 200])
        let url = try #require(URL(string: "https://music.youtube.com/youtubei/v1/browse"))
        var signed = 0
        var answers: [Int] = []
        let (_, response) = try await HTTP.data(
            for: URLRequest(url: url), session: session, retries: 1, retryDelay: { _ in .zero },
            sign: { request in
                signed += 1
                request.setValue("\(signed)", forHTTPHeaderField: "X-Attempt")
            },
            answered: { answers.append($0.statusCode) }
        )
        #expect(response.statusCode == 200 && answers == [403, 200])
        #expect(Self.stub.seenRequests.withLock { $0.map { $0.value(forHTTPHeaderField: "X-Attempt") } } == ["1", "2"])
    }

    @Test func countsAnswersAndFailsAtOnceWhenRefusedAfterAPause() async throws {
        let refusals = Refusals { $0 >= Refusals.run ? .milliseconds(300) : nil }
        for _ in 1..<Refusals.run { refusals.answered(refused: true) }
        // The run's last refusal, which pauses what follows.
        await #expect(throws: YTMError(status: 403)) { try await ask([403], retries: 0, refusals: refusals) }
        await #expect(throws: YTMError(status: 403)) { try await ask([403, 403], retries: 2, refusals: refusals) }
        #expect(requests == 1, "refused after the pause, so not retried")
    }

    @Test func failsAtOnceOnARefusalOrWithoutRetries() async {
        await #expect(throws: YTMError(status: 404)) { try await ask([404], retries: 2) }
        #expect(requests == 1)
        await #expect(throws: YTMError(status: 503)) { try await ask([503], retries: 0) }
        #expect(requests == 1)
    }

    @Test func failsAtOnceWhenRefusedForWantOfPermission() async {
        let denied = #"{"error":{"code":403,"message":"The caller does not have permission"}}"#
        await #expect(throws: YTMError(status: 403)) { try await ask([403], retries: 2, body: denied) }
        #expect(requests == 1)
    }

    @Test func retriesAsRustypipeDoes() {
        #expect(HTTP.isTransient(status: 429) && HTTP.isTransient(status: 500) && HTTP.isTransient(status: 503))
        #expect(!HTTP.isTransient(status: 400) && !HTTP.isTransient(status: 404) && !HTTP.isTransient(status: 403))
        #expect(HTTP.isStrayRefusal(status: 403, body: Data()) && HTTP.isStrayRefusal(status: 403, body: Data("not json".utf8)))
        #expect(HTTP.isStrayRefusal(status: 403, body: Data(#"{"error":{"message":"Request refused"}}"#.utf8)))
        let denied = Data(#"{"error":{"message":"The caller does not have permission"}}"#.utf8)
        #expect(!HTTP.isStrayRefusal(status: 403, body: denied))
        #expect(!HTTP.isStrayRefusal(status: 404, body: Data()))
        for _ in 0..<20 {
            #expect((Duration.seconds(1)...Duration.milliseconds(1500)).contains(HTTP.retryDelay(after: 0)))
            #expect((Duration.milliseconds(2400)...Duration.milliseconds(4500)).contains(HTTP.retryDelay(after: 1)))
            #expect(HTTP.retryDelay(after: 8) == .seconds(60), "at most a minute")
        }
    }
}
