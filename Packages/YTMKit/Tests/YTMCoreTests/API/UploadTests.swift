import Foundation
import Synchronization
import Testing
@testable import YTMCore

/// Answers a start with `target` as the upload URL and the file with `finished`, or a redirect to `redirect` from elsewhere,
/// keeping each request and its body
private final class UploadServer: URLProtocol {
    static let target = Mutex<String?>(nil)
    static let finished = Mutex(200)
    static let redirect = Mutex<URL?>(nil)
    static let requests = Mutex<[(request: URLRequest, body: Data)]>([])

    static func reset(target: String?, finished: Int = 200, redirect: URL? = nil) {
        self.target.withLock { $0 = target }
        self.finished.withLock { $0 = finished }
        self.redirect.withLock { $0 = redirect }
        requests.withLock { $0 = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.withLock { $0.append((request, Self.body(of: request))) }
        var headers: [String: String] = [:]
        var status = 200
        var moved: URLRequest?
        if request.value(forHTTPHeaderField: "X-Goog-Upload-Command") == "start" {
            headers["X-Goog-Upload-URL"] = Self.target.withLock(\.self)
        } else if let redirect = Self.redirect.withLock(\.self), request.url != redirect {
            status = 307
            headers["Location"] = redirect.absoluteString
            moved = request
            moved?.url = redirect
        } else {
            status = Self.finished.withLock(\.self)
        }
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else { return }
        if let moved { client?.urlProtocol(self, wasRedirectedTo: moved, redirectResponse: response) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// A protocol sees a body as a stream
    private static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { return body }
            body.append(buffer, count: read)
        }
    }
}

@Suite(.serialized) struct UploadTests {
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadServer.self]
        return URLSession(configuration: config)
    }()

    /// VisitorData's saved file, in the same shape, so no visitor ID is fetched
    private struct Saved: Codable, Sendable {
        let value: String
        let fetched: Date
    }

    private func client(signedIn: Bool) async throws -> (YTMusic, GoogleAuth) {
        let auth = GoogleAuth(persists: false)
        if signedIn {
            let cookie = try #require(HTTPCookie(properties: [.name: "SAPISID", .value: "abc", .domain: ".youtube.com", .path: "/"]))
            try await auth.signIn(cookies: [cookie])
        } else {
            await auth.signOut()
        }
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-upload-\(UUID().uuidString)"))
        store.save(Saved(value: "visitor", fetched: .now), to: .visitor)
        return (YTMusic(auth: auth, store: store), auth)
    }

    private func song(_ name: String, _ bytes: Data = Data([1, 2, 3, 4, 5])) throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: "ytm-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try bytes.write(to: file)
        return file
    }

    @Test func startsThenSendsTheFileWithTheAccountsHeaders() async throws {
        let (api, auth) = try await client(signedIn: true)
        let target = "https://upload.youtube.com/upload/usermusic/http?authuser=0&upload_id=abc&upload_protocol=resumable"
        UploadServer.reset(target: target)
        try await api.upload(try song("Song & Co=1+2%.mp3"), session: session) { _ in }
        await auth.signOut()

        let sent = UploadServer.requests.withLock(\.self)
        try #require(sent.count == 2)
        let start = sent[0].request
        #expect(start.httpMethod == "POST")
        #expect(start.url?.absoluteString == "https://upload.youtube.com/upload/usermusic/http?authuser=0")
        #expect(String(decoding: sent[0].body, as: UTF8.self) == "filename=Song %26 Co%3D1%2B2%25.mp3", "only what would break the form is escaped")
        #expect(start.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded;charset=utf-8")
        #expect(start.value(forHTTPHeaderField: "X-Goog-Upload-Command") == "start")
        #expect(start.value(forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length") == "5")
        #expect(start.value(forHTTPHeaderField: "X-Goog-Upload-Protocol") == "resumable")
        for (request, _) in sent {
            #expect(request.value(forHTTPHeaderField: "Cookie") == "SAPISID=abc")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("SAPISIDHASH ") == true)
            #expect(request.value(forHTTPHeaderField: "X-Goog-AuthUser") == "0")
            #expect(request.value(forHTTPHeaderField: "X-Goog-Visitor-Id") == "visitor")
            #expect(request.value(forHTTPHeaderField: "Origin") == "https://music.youtube.com")
        }
        let finalize = sent[1].request
        #expect(finalize.httpMethod == "POST")
        #expect(finalize.url?.absoluteString == target)
        #expect(finalize.value(forHTTPHeaderField: "X-Goog-Upload-Command") == "upload, finalize")
        #expect(finalize.value(forHTTPHeaderField: "X-Goog-Upload-Offset") == "0")
        #expect(sent[1].body == Data([1, 2, 3, 4, 5]))
    }

    @Test(arguments: [
        "https://lh3.googleusercontent.com/upload?id=1", "https://rr1.googlevideo.com/upload?id=1",
        "http://upload.youtube.com/upload?id=1", "https://upload.youtube.com.example.org/upload?id=1",
    ])
    func sendsNothingToAnUploadURLOffYouTube(target: String) async throws {
        let (api, auth) = try await client(signedIn: true)
        UploadServer.reset(target: target)
        await #expect(throws: YTMError.blocked) { try await api.upload(try song("song.mp3"), session: session) { _ in } }
        await auth.signOut()
        #expect(UploadServer.requests.withLock(\.self).count == 1, "the file and the account's cookies stay")
    }

    @Test func failsWhenTheFileIsRefused() async throws {
        let (api, auth) = try await client(signedIn: true)
        UploadServer.reset(target: "https://upload.youtube.com/upload?id=1", finished: 403)
        await #expect(throws: YTMError(status: 403)) { try await api.upload(try song("song.mp3"), session: session) { _ in } }
        await auth.signOut()
        #expect(UploadServer.requests.withLock(\.self).count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func followsARedirectWithinYouTubeOnly() async throws {
        let (api, auth) = try await client(signedIn: true)
        let target = "https://upload.youtube.com/upload?id=1"
        let within = try #require(URL(string: "https://music.youtube.com/upload?id=2"))
        UploadServer.reset(target: target, redirect: within)
        try await api.upload(try song("song.mp3"), session: session) { _ in }
        #expect(UploadServer.requests.withLock(\.self).map(\.request.url).dropFirst() == [URL(string: target), within])

        UploadServer.reset(target: target, redirect: URL(string: "https://lh3.googleusercontent.com/upload?id=2"))
        await #expect(throws: YTMError(status: 307)) { try await api.upload(try song("song.mp3"), session: session) { _ in } }
        await auth.signOut()
        #expect(UploadServer.requests.withLock(\.self).count == 2, "the file and the account's cookies stay")
    }

    @Test func reportsEachWholePercentOnce() {
        nonisolated(unsafe) var told: [Double] = []
        let delegate = UploadDelegate { told.append($0) }
        let task = session.dataTask(with: URL(filePath: "/"))
        for (sent, total): (Int64, Int64) in [(5, 0), (0, 1000), (4, 1000), (10, 1000), (15, 1000), (999, 1000), (1000, 1000)] {
            delegate.urlSession(session, task: task, didSendBodyData: 0, totalBytesSent: sent, totalBytesExpectedToSend: total)
        }
        #expect(told == [0, 0.01, 0.99, 1])
    }

    @Test func failsWithoutAnUploadURL() async throws {
        let (api, auth) = try await client(signedIn: true)
        UploadServer.reset(target: nil)
        let error = await #expect(throws: YTMError.self) { try await api.upload(try song("song.mp3"), session: session) { _ in } }
        await auth.signOut()
        #expect(error?.kind == .parse)
        #expect(UploadServer.requests.withLock(\.self).count == 1)
    }

    @Test func refusesOtherTypesLargeFilesAndSignedOutBeforeSending() async throws {
        #expect(try YTMusic.checkUpload(URL(filePath: "/a/song.FLAC"), size: 1) == 1)
        #expect(try YTMusic.checkUpload(URL(filePath: "/a/song.ogg"), size: (300 << 20) - 1) == (300 << 20) - 1)
        #expect(throws: YTMError.self) { try YTMusic.checkUpload(URL(filePath: "/a/song.m4a"), size: 300 << 20) }
        #expect(throws: YTMError.self) { try YTMusic.checkUpload(URL(filePath: "/a/song.mp3"), size: 0) }
        #expect(throws: YTMError.self) { try YTMusic.checkUpload(URL(filePath: "/a/song.mp3"), size: -1) }
        #expect(throws: YTMError.self) { try YTMusic.checkUpload(URL(filePath: "/a/song.mp3"), size: nil) }
        #expect(throws: YTMError.self) { try YTMusic.checkUpload(URL(filePath: "/a/song.wav"), size: 1) }
        #expect(throws: YTMError.self) { try YTMusic.checkUpload(URL(filePath: "/a/mp3"), size: 1) }

        UploadServer.reset(target: "https://upload.youtube.com/upload?id=1")
        let (api, auth) = try await client(signedIn: true)
        let refused = await #expect(throws: YTMError.self) { try await api.upload(try song("song.wav"), session: session) { _ in } }
        await auth.signOut()
        #expect(refused?.kind == .refused)
        let (signedOut, _) = try await client(signedIn: false)
        let unsigned = await #expect(throws: YTMError.self) { try await signedOut.upload(try song("song.mp3"), session: session) { _ in } }
        #expect(unsigned?.kind == .notSignedIn)
        #expect(UploadServer.requests.withLock(\.self).isEmpty)
    }
}
