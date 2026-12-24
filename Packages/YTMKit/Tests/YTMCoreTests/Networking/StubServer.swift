import Foundation
import Synchronization

/// A suite's own replies and the requests it was sent, so suites running in parallel never share them
final class StubLog: Sendable {
    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
        /// Answers only a request with this field mask, for replies to requests sent at once
        var mask: String?
        /// Fails the request instead of answering it
        var error: URLError?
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

/// Answers each request with the suite's next reply for it, a 500 once they run out
final class StubServer<Suite: StubbedSuite>: URLProtocol {
    static var session: URLSession { ephemeralStubSession(for: Self.self) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        // One already cancelled can still start, late enough to take the next test's reply
        guard task?.state == .running else { return }
        var seen = request
        // Its stream reads only once, so kept as data for the tests
        if request.httpBodyStream != nil { seen.httpBody = requestBody(of: request) }
        Suite.stub.seenRequests.withLock { $0.append(seen) }
        let mask = request.value(forHTTPHeaderField: "X-Goog-FieldMask") ?? ""
        let reply = Suite.stub.replies.withLock { replies in
            replies.firstIndex { $0.mask.map { mask.contains($0) } ?? true }.map { replies.remove(at: $0) }
                ?? StubLog.Reply(status: 500, headers: [:], body: Data())
        }
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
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
