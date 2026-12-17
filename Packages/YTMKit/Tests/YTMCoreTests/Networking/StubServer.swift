import Foundation
import Synchronization

/// A suite's own replies and the requests it was sent, so suites running in parallel never share them
final class StubLog: Sendable {
    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    let replies = Mutex<[Reply]>([])
    let seenRequests = Mutex<[URLRequest]>([])

    func reset(_ replies: [Reply]) {
        self.replies.withLock { $0 = replies }
        seenRequests.withLock { $0 = [] }
    }
}

/// A suite answered by `StubServer`
protocol StubbedSuite {
    static var stub: StubLog { get }
}

/// Answers each request with the suite's next reply, a 500 once they run out
final class StubServer<Suite: StubbedSuite>: URLProtocol {
    static var session: URLSession { ephemeralStubSession(for: Self.self) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Suite.stub.seenRequests.withLock { $0.append(request) }
        let reply = Suite.stub.replies.withLock { $0.isEmpty ? StubLog.Reply(status: 500, headers: [:], body: Data()) : $0.removeFirst() }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Ephemeral session backed by a single test `URLProtocol` subclass
func ephemeralStubSession(for protocolClass: URLProtocol.Type) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [protocolClass]
    return URLSession(configuration: config)
}

/// Shared Gregorian GMT calendar for deterministic date-based tests
let gmtCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
}()

/// Holds a request until the test has attached all its readers
actor CallGate {
    private(set) var runs = 0
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var entered: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        runs += 1
        for waiter in entered { waiter.resume() }
        entered = []
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitUntilEntered() async {
        guard runs == 0 else { return }
        await withCheckedContinuation { entered.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiting { waiter.resume() }
        waiting = []
    }
}
