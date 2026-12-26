import Foundation
import os
import Synchronization
import Testing
@testable import YTMCore

@Suite(.serialized) struct ConditionalHTTPAndReleaseTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<ConditionalHTTPAndReleaseTests>.session

    @Test func conditionalDataHandles200And304WithAndWithoutLimit() async throws {
        let url = try #require(URL(string: "https://api.github.com/repos/Visxoz/Lily-ios/releases/latest"))
        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"tag-1\""], body: Data("hello".utf8)),
            .init(status: 304, headers: ["ETag": "\"tag-1\""], body: Data()),
            .init(status: 304, headers: ["ETag": "\"tag-1\""], body: Data()),
            .init(status: 200, headers: [:], body: Data("12345".utf8)),
        ])

        let modified = try await HTTP.conditionalData(for: URLRequest(url: url), etag: nil, session: session)
        guard case .modified(let body, let response) = modified else {
            Issue.record("expected modified response")
            return
        }
        #expect(body == Data("hello".utf8))
        #expect(response.value(forHTTPHeaderField: "ETag") == "\"tag-1\"")

        let notModified = try await HTTP.conditionalData(for: URLRequest(url: url), etag: "\"tag-1\"", session: session)
        guard case .notModified(let r304) = notModified else {
            Issue.record("expected 304 response")
            return
        }
        #expect(r304.statusCode == 304)

        let limited304 = try await HTTP.conditionalData(for: URLRequest(url: url), etag: "\"tag-1\"", session: session, limit: 16)
        guard case .notModified = limited304 else {
            Issue.record("expected 304 on limited stream")
            return
        }

        await #expect(throws: YTMError(status: 413)) {
            _ = try await HTTP.conditionalData(for: URLRequest(url: url), etag: nil, session: session, limit: 4)
        }

        let blocked = try #require(URL(string: "https://example.com/file"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.conditionalData(for: URLRequest(url: blocked), etag: nil, session: session)
        }

        let seen = Self.stub.seenRequests.withLock(\.self)
        try #require(seen.count == 4)
        #expect(seen[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(seen[1].value(forHTTPHeaderField: "If-None-Match") == "\"tag-1\"")
        #expect(seen[2].value(forHTTPHeaderField: "If-None-Match") == "\"tag-1\"")
    }

    @Test func etagStorePersistsAndValidatesExtendedAttributes() throws {
        let file = URL.temporaryDirectory.appending(path: "ytm-etag-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(ETagStore.load(for: file) == nil)
        ETagStore.save("\"abc\"", for: file)
        #expect(ETagStore.load(for: file) == "\"abc\"")

        // Rejects empty strings and ASCII control bytes while allowing HTAB
        #expect(!ETagStore.isValid(""))
        #expect(ETagStore.isValid("W/\"a\tb\""))
        for bad in ["bad\r\nheader", "bad\0nul", "bad\u{07}bel", "bad\u{1F}us", "bad\u{7F}del"] {
            #expect(!ETagStore.isValid(bad))
        }
        ETagStore.save("bad\r\nheader", for: file)
        #expect(ETagStore.load(for: file) == nil, "invalid header clears stored ETag")

        // Oversized ETags clear any stale xattr instead of leaving the old one behind
        ETagStore.save("\"kept\"", for: file)
        #expect(ETagStore.load(for: file) == "\"kept\"")
        ETagStore.save(String(repeating: "a", count: ETagStore.maxLength + 1), for: file)
        #expect(ETagStore.load(for: file) == nil, "oversized ETag removes existing xattr")
    }

    @Test func appReleaseCachesFor24HoursAndRevalidatesWith304() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-release-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appending(path: "app-release.json", directoryHint: .notDirectory)
        let start = Date(timeIntervalSince1970: 1_750_000_000)

        // Corrupt cache is ignored and refetched cleanly
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: cache)

        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"rel-1\""], body: Data(#"{"tag_name":"v1.2.0"}"#.utf8)),
            .init(status: 304, headers: ["ETag": "\"rel-1\""], body: Data()),
        ])

        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: start))
        // Within 24 hours, zero network calls
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: start.addingTimeInterval(3_600)))
        #expect(await !AppRelease.hasUpdate(current: "1.2.0", cacheFile: cache, session: session, now: start.addingTimeInterval(3_600)))
        #expect(Self.stub.seenRequests.withLock(\.self).count == 1)

        // Past 24 hours, sends If-None-Match and refreshes timestamp on 304
        let nextDay = start.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay))
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay.addingTimeInterval(600)))

        let seen = Self.stub.seenRequests.withLock(\.self)
        try #require(seen.count == 2)
        #expect(!seen[0].allowsConstrainedNetworkAccess)
        #expect(seen[0].assumesHTTP3Capable)
        #expect(seen[1].value(forHTTPHeaderField: "If-None-Match") == "\"rel-1\"")
        #expect(!seen[1].allowsConstrainedNetworkAccess)
        #expect(seen[1].assumesHTTP3Capable)

        // An invalid ETag on 304 preserves the cached ETag rather than replacing it
        Self.stub.reset([
            .init(status: 304, headers: ["ETag": ""], body: Data()),
            .init(status: 304, headers: ["ETag": "\"rel-2\""], body: Data()),
        ])
        let dayThree = nextDay.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: dayThree))
        let afterInvalid = try JSONDecoder().decode(AppRelease.CachedCheck.self, from: Data(contentsOf: cache))
        #expect(afterInvalid.etag == "\"rel-1\"", "empty ETag on 304 keeps previous valid ETag")

        let dayFour = dayThree.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: dayFour))
        let afterValid = try JSONDecoder().decode(AppRelease.CachedCheck.self, from: Data(contentsOf: cache))
        #expect(afterValid.etag == "\"rel-2\"", "valid updated ETag on 304 replaces previous ETag")
    }

    @Test func appReleaseKeepsNotesThrough304AndRefetchesAPreNotesCache() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-release-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = dir.appending(path: "app-release.json", directoryHint: .notDirectory)
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Written before notes were kept, so the ETag mustn't be sent
        try JSONEncoder().encode(AppRelease.CachedCheck(etag: "\"old\"", checkedAt: start, latestTag: "v1.2.0")).write(to: cache)

        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"rel-1\""], body: Data(###"{"tag_name":"v1.2.0","body":"## Changelog\n\n- Fixed."}"###.utf8)),
            .init(status: 304, headers: ["ETag": "\"rel-1\""], body: Data()),
        ])
        let nextDay = start.addingTimeInterval(25 * 3_600)
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay))
        #expect(await AppRelease.hasUpdate(current: "1.1.0", cacheFile: cache, session: session, now: nextDay.addingTimeInterval(25 * 3_600)))

        let seen = Self.stub.seenRequests.withLock(\.self)
        try #require(seen.count == 2)
        #expect(seen[0].value(forHTTPHeaderField: "If-None-Match") == nil)
        #expect(seen[1].value(forHTTPHeaderField: "If-None-Match") == "\"rel-1\"")
        let notes = AppRelease.notes(cacheFile: cache)
        #expect(notes?.version == "1.2.0")
        #expect(notes?.text == "## Changelog\n\n- Fixed.")
    }

    @Test func conditionalFilePreservesETagOnInvalidOrUnchanged304AndUpdatesWhenValid() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-condfile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "list.txt", directoryHint: .notDirectory)
        let url = try #require(URL(string: "https://raw.githubusercontent.com/org/repo/main/file.txt"))
        let log = Logger(subsystem: "Lily", category: "Tests")
        let unread = YTMError(.parse, "unread")

        Self.stub.reset([
            .init(status: 200, headers: ["ETag": "\"v1\""], body: Data("ok".utf8)),
            .init(status: 304, headers: ["ETag": ""], body: Data()),
            .init(status: 304, headers: ["ETag": "bad\u{07}etag"], body: Data()),
            .init(status: 304, headers: ["ETag": "\"v1\""], body: Data()),
            .init(status: 304, headers: ["ETag": "\"v2\""], body: Data()),
        ])

        let first = try await HTTP.conditionalFile(
            at: file, from: url, existing: nil, session: session,
            allowing: HTTP.githubFiles, limit: 128, log: log, unread: unread
        ) { String(decoding: $0, as: UTF8.self) }
        #expect(first == "ok" && ETagStore.load(for: file) == "\"v1\"")

        for expected in ["\"v1\"", "\"v1\"", "\"v1\"", "\"v2\""] {
            let value = try await HTTP.conditionalFile(
                at: file, from: url, existing: first, session: session,
                allowing: HTTP.githubFiles, limit: 128, log: log, unread: unread
            ) { String(decoding: $0, as: UTF8.self) }
            #expect(value == "ok")
            #expect(ETagStore.load(for: file) == expected)
        }
    }

    @Test func unredirectedEnforcesAllowlistLimitAndPreservesStatusBodies() async throws {
        let discord = try #require(URL(string: "https://discord.com/api/v10/oauth2/token"))
        Self.stub.reset([
            .init(status: 429, headers: ["Retry-After": "5"], body: Data(#"{"retry_after":5}"#.utf8)),
            .init(status: 200, headers: [:], body: Data("12345".utf8)),
        ])
        let (body, response) = try await HTTP.unredirected(URLRequest(url: discord), session: session, limit: 128)
        #expect(response.statusCode == 429)
        #expect(body == Data(#"{"retry_after":5}"#.utf8))

        await #expect(throws: URLError.self) {
            _ = try await HTTP.unredirected(URLRequest(url: discord), session: session, limit: 4)
        }
        let blocked = try #require(URL(string: "https://example.com/token"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.unredirected(URLRequest(url: blocked), session: session)
        }
    }

    @Test func boundedDownloadEnforcesAllowlistLimitAndStatus() async throws {
        let url = try #require(URL(string: "https://canvaz.scdn.co/clip.mp4"))
        Self.stub.reset([
            .init(status: 200, headers: ["Content-Length": "4"], body: Data("clip".utf8)),
            .init(status: 200, headers: ["Content-Length": "10"], body: Data("0123456789".utf8)),
            .init(status: 429, headers: ["Retry-After": "60"], body: Data("busy".utf8)),
            .init(status: 429, headers: ["Content-Length": "32"], body: Data(repeating: UInt8(ascii: "x"), count: 32)),
        ])
        let statuses = Mutex<[Int]>([])
        let answer: @Sendable (HTTPURLResponse) -> Void = { http in statuses.withLock { $0.append(http.statusCode) } }
        let file = try await HTTP.download(URLRequest(url: url), session: session, limit: 4, answered: answer)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == Data("clip".utf8))

        await #expect(throws: YTMError(status: 413)) {
            _ = try await HTTP.download(URLRequest(url: url), session: session, limit: 4, answered: answer)
        }
        await #expect(throws: YTMError(status: 429)) {
            _ = try await HTTP.download(URLRequest(url: url), session: session, limit: 128, answered: answer)
        }
        // Oversized non-2xx error body reports its HTTP status rather than 413
        await #expect(throws: YTMError(status: 429)) {
            _ = try await HTTP.download(URLRequest(url: url), session: session, limit: 4, answered: answer)
        }
        #expect(statuses.withLock(\.self) == [200, 200, 429, 429], "each answer reported once")

        let blocked = try #require(URL(string: "https://example.com/clip.mp4"))
        await #expect(throws: YTMError.blocked) {
            _ = try await HTTP.download(URLRequest(url: blocked), session: session) { _ in }
        }
    }

    @Test func innerTubePostTakesCookiesIndependentlyOfWatchesSession() async throws {
        let auth = try await signedInAuth()
        let dir = URL.temporaryDirectory.appending(path: "ytm-cookies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        let tube = InnerTube(auth: auth, store: store, session: session)

        // watchesSession: false still rotates Set-Cookie without firing signInLost
        let signedOutPayload = Data(#"{"responseContext":{"serviceTrackingParams":[{"params":[{"key":"logged_in","value":"0"}]}]}}"#.utf8)
        Self.stub.reset([
            .init(status: 200, headers: ["Set-Cookie": "SIDCC=rot1; Domain=.youtube.com; Path=/"], body: signedOutPayload),
        ])
        _ = try await tube.post("account/account_menu", watchesSession: false)
        #expect(await auth.sessionCookie == "SAPISID=abc; SIDCC=rot1")
        // Cancelling ends the wait, yet a loss already reported still comes through
        let lost = Task { await auth.signInLost.contains { _ in true } }
        lost.cancel()
        #expect(await !lost.value)
    }
}
