import CryptoKit
import Foundation
import os

/// A signed-in Google login as the accounts list shows it, its cookie left inside `GoogleAuth`.
public struct SignedInAccount: Hashable, Sendable, Identifiable {
    public let id: UUID
    /// Nil until the account first loads on it
    public let account: Account?
    /// The brand channel picked on it, nil for its own
    public let page: String?
    public let isActive: Bool
}

/// YouTube's cookies, one `Cookie` header per signed-in login kept together in the Keychain, and the `Authorization`
/// hashes derived from them.
public actor GoogleAuth {
    public static let shared = GoogleAuth()

    /// One Google login and the channel picked on it, with how it last looked for the accounts list.
    struct Session: Codable, Equatable, Sendable {
        let id: UUID
        var cookie: String
        /// The brand channel's page ID, nil for the login's own channel
        var page: String?
        var account: Account?
    }

    struct Sessions: Codable, Equatable, Sendable {
        var list: [Session] = []
        var active: UUID?

        var current: Session? { list.first { $0.id == active } }
    }

    private static let sessionsKey = "google.sessions"
    /// Where builds with one account kept their cookie, moved into `sessionsKey` on first read.
    private static let legacyKey = "google.cookie"
    private static let renewedKey = "google.renewed"
    static let log = Logger(subsystem: "Lily", category: "GoogleAuth")
    /// The cookies the Authorization hashes are made from.
    private static let sessionCookies = ["SAPISID", "__Secure-1PAPISID", "__Secure-3PAPISID"]
    /// Essential YouTube and Google auth and consent cookies, dropping tracking and preference bloat
    static let essentialCookies: Set<String> = [
        "SID", "HSID", "SSID", "APISID", "SAPISID",
        "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PAPISID", "__Secure-3PAPISID",
        "__Secure-1PSIDTS", "__Secure-3PSIDTS", "__Secure-1PSIDCC", "__Secure-3PSIDCC",
        "LOGIN_INFO", "SOCS", "CONSENT", "SIDCC",
    ]
    /// Lets a Set-Cookie full of tracking cookies skip parsing with a single-pass UTF-8 check
    private static let essentialCookieBytes = essentialCookies.map { Array($0.utf8) }
    /// What tells a login apart, first found first; sign-in waits for one, as Windows's google_sign_in.rs.
    public static let loginCookies = ["SAPISID", "__Secure-3PAPISID"]

    /// Whether session cookies and renewal timestamps are backed by the Keychain, false for isolated tests
    private let persists: Bool
    private let persistDelay: Duration
    private let saveSessions: (@Sendable (Data) -> Bool)?
    private let encoder = JSONEncoder()
    /// Coalesces rapid `Set-Cookie` rotations into one Keychain write
    private var pendingPersist: Task<Void, Never>?
    private var needsPersist = false
    /// Reuses the derived Authorization header across requests landing in the same second
    private var cachedAuth: (cookie: String, origin: String, time: Int, header: String?)?

    /// Read lazily, on this actor rather than whichever thread made the instance.
    private lazy var saved: Sessions = persists ? Self.loadSessions() : Sessions()
    private var cookie: String? { saved.current?.cookie }
    /// When the cookies were last sent for renewing, kept so the gap between renewals holds across launches.
    private lazy var renewed: Date? = persists
        ? Keychain.data(for: Self.renewedKey)
            .flatMap { Double(String(decoding: $0, as: UTF8.self)) }
            .map { Date(timeIntervalSince1970: $0) }
        : nil

    /// Yields when YouTube answers a signed-in request as signed out, as it does once the session has ended. Answers
    /// arriving while nothing waits wake the next wait. One reader, the app.
    public nonisolated let signInLost: AsyncStream<Void>
    private nonisolated let lost: AsyncStream<Void>.Continuation

    public init() {
        self.init(persists: true)
    }

    init(persists: Bool, persistDelay: Duration = .seconds(2), saveSessions: (@Sendable (Data) -> Bool)? = nil) {
        self.persists = persists
        self.persistDelay = persistDelay
        self.saveSessions = saveSessions
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        signInLost = stream
        lost = continuation
    }

    isolated deinit {
        pendingPersist?.cancel()
    }

    /// Waits for the first unlock after a restart, as the logins and proxy are read once and locked ones would pass
    /// for none until the app next starts
    @concurrent
    public static func waitForUnlock() async throws {
        while [sessionsKey, legacyKey, Proxy.keychainKey].contains(where: Keychain.isLocked) {
            try await Task.sleep(for: .seconds(1))
        }
    }

    public var isSignedIn: Bool { cookie != nil }

    /// The stored `Cookie` header, kept current by the cookies signed-in answers set.
    var sessionCookie: String? { cookie }

    /// The login and its channel, safe to use as a key without keeping a copy of the cookie
    struct Identity: Hashable, Sendable {
        let id: UUID?
        let page: String?
    }

    var identity: Identity {
        let current = saved.current
        return Identity(id: current?.id, page: current?.page)
    }

    public var activeID: UUID? { saved.active }

    public var accounts: [SignedInAccount] {
        saved.list.map { SignedInAccount(id: $0.id, account: $0.account, page: $0.page, isActive: $0.id == saved.active) }
    }

    /// How long until the next renewal is due; all of `interval` signed out, zero when none was noted within it.
    public func renewalDue(every interval: Duration) -> Duration {
        cookie == nil ? interval : Duration.left(of: interval, since: renewed, now: .now)
    }

    func noteRenewal() {
        let now = Date.now
        renewed = now
        if persists { Keychain.set(Data(String(now.timeIntervalSince1970).utf8), for: Self.renewedKey) }
    }

    /// Adds the session cookies of .youtube.com / .google.com read from the sign-in web view and makes them the active login.
    public func signIn(cookies: [HTTPCookie]) throws {
        guard let header = Self.cookieHeader(cookies) else {
            throw YTMError(.notSignedIn, String(localized: "Signing in didn't finish: Google gave no session. Try again."))
        }
        let session = Session(id: UUID(), cookie: header)
        saved.list.append(session)
        saved.active = session.id
        cachedAuth = nil
        persist()
        // Fresh cookies need no renewal for the first interval
        noteRenewal()
    }

    /// Drops the active login, the next one taking over if any is left.
    public func signOut() {
        guard let active = saved.active else { return }
        remove(active)
    }

    public func remove(_ id: UUID) {
        saved.list.removeAll { $0.id == id }
        if saved.active == id { saved.active = saved.list.first?.id }
        cachedAuth = nil
        persist()
    }

    /// False when `id` is gone or already active.
    public func activate(_ id: UUID) -> Bool {
        guard saved.active != id, saved.list.contains(where: { $0.id == id }) else { return false }
        saved.active = id
        cachedAuth = nil
        persist()
        return true
    }

    /// Acts as the brand channel `page` on the active login, or its own channel for nil, false when nothing changed.
    public func choose(page: String?) -> Bool {
        guard let index = activeIndex, page.map(Self.isPageID) != false, saved.list[index].page != page else { return false }
        saved.list[index].page = page
        // The old channel's name and picture
        saved.list[index].account = nil
        persist()
        return true
    }

    /// Keeps how login `id` looks for the accounts list, unless another became active meanwhile. Another login on its
    /// own channel with the same handle is the same Google account, dropped so signing in again doesn't list it twice.
    public func remember(_ account: Account, for id: UUID?) {
        guard let id, id == saved.active, let index = activeIndex else { return }
        let before = saved
        saved.list[index].account = account
        // Brand channels can be shared between Google accounts, so only own channels say it's the same one
        if let handle = account.handle, saved.list[index].page == nil {
            saved.list.removeAll { $0.id != id && $0.page == nil && $0.account?.handle == handle }
        }
        if saved != before { persist() }
    }

    private var activeIndex: Int? { saved.list.firstIndex { $0.id == saved.active } }

    /// Writes any debounced cookie rotations to the Keychain right away, as when leaving the foreground
    public func flush() {
        guard needsPersist else { return }
        persist()
    }

    private func persist() {
        pendingPersist?.cancel()
        pendingPersist = nil
        needsPersist = false
        guard persists || saveSessions != nil, let data = try? encoder.encode(saved) else { return }
        let wrote = if let saveSessions {
            saveSessions(data)
        } else {
            Keychain.set(data, for: Self.sessionsKey)
        }
        if !wrote { needsPersist = true }
    }

    private func persistSoon() {
        guard persists || saveSessions != nil else { return }
        needsPersist = true
        guard pendingPersist == nil else { return }
        let delay = persistDelay
        pendingPersist = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            await self.finishScheduledPersist()
        }
    }

    private func finishScheduledPersist() {
        guard !Task.isCancelled else { return }
        pendingPersist = nil
        flush()
    }

    /// Moves the one cookie older builds kept into the list, deleting it only once the list is saved
    private static func loadSessions() -> Sessions {
        if let data = Keychain.data(for: sessionsKey) { return sessions(from: data) }
        guard let legacy = Keychain.data(for: legacyKey) else { return Sessions() }
        let migrated = migrated(legacy: legacy)
        if let data = try? JSONEncoder().encode(migrated), Keychain.set(data, for: sessionsKey) {
            Keychain.set(nil, for: legacyKey)
        }
        return migrated
    }

    /// Unreadable reads as signed out, cookies pruned, bad page IDs dropped and a lost active login replaced.
    static func sessions(from data: Data) -> Sessions {
        guard var sessions = try? JSONDecoder().decode(Sessions.self, from: data) else { return Sessions() }
        for index in sessions.list.indices {
            sessions.list[index].cookie = pruned(sessions.list[index].cookie)
            if sessions.list[index].page.map(isPageID) == false { sessions.list[index].page = nil }
        }
        if sessions.current == nil { sessions.active = sessions.list.first?.id }
        return sessions
    }

    static func migrated(legacy: Data) -> Sessions {
        let session = Session(id: UUID(), cookie: pruned(String(decoding: legacy, as: UTF8.self)))
        return Sessions(list: [session], active: session.id)
    }

    /// Goes into every request body, so digits only, as Google's page IDs are.
    static func isPageID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// A retry can use a renewed cookie, but never one from another login or channel
    func headers(origin: String, for expected: Identity) throws -> [String: String]? {
        guard identity == expected else { throw CancellationError() }
        return headers(origin: origin)
    }

    /// Nil when signed out.
    func headers(origin: String) -> [String: String]? {
        guard let cookie else { return nil }
        let now = Int(Date.now.timeIntervalSince1970)
        let authHeader: String?
        if let cachedAuth, cachedAuth.cookie == cookie, cachedAuth.origin == origin, cachedAuth.time == now {
            authHeader = cachedAuth.header
        } else {
            authHeader = Self.authorization(cookie: cookie, origin: origin, time: now)
            cachedAuth = (cookie, origin, now, authHeader)
        }
        var headers = ["Cookie": cookie, "X-Goog-AuthUser": "0", "X-Origin": origin, "Origin": origin]
        headers["Authorization"] = authHeader
        return headers
    }

    /// Skips HTTPCookie parsing when a reply only rotates tracking cookies
    static func mayContainEssentialCookie(_ header: String) -> Bool {
        let bytes = header.utf8
        var tokenStart = bytes.startIndex
        var index = bytes.startIndex
        while index < bytes.endIndex {
            switch bytes[index] {
            case UInt8(ascii: "="):
                let slice = bytes[tokenStart..<index]
                let count = slice.count
                if count >= 3, count <= 17,
                   essentialCookieBytes.contains(where: { $0.count == count && slice.elementsEqual($0) }) {
                    return true
                }
                tokenStart = bytes.index(after: index)
            case UInt8(ascii: ","), UInt8(ascii: ";"), UInt8(ascii: " "), UInt8(ascii: "\t"):
                tokenStart = bytes.index(after: index)
            default:
                break
            }
            bytes.formIndex(after: &index)
        }
        return false
    }

    /// Takes in an answer's Set-Cookies as a browser does, so the stored session keeps up with Google rotating it
    /// Answers for a login other than sent's, or off youtube.com after a redirect, are left out
    func take(_ response: HTTPURLResponse, sent: String) {
        guard let setCookie = response.value(forHTTPHeaderField: "Set-Cookie"),
              let url = response.url, HTTP.isYouTube(url.host()),
              Self.mayContainEssentialCookie(setCookie),
              let stored = cookie, let login = Self.login(sent), Self.login(stored) == login
        else { return }
        // Foundation splits the joined header, whose Expires dates hold commas too.
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": setCookie], for: url)
        guard let merged = Self.merge(stored, setting: cookies, now: .now), let index = activeIndex else { return }
        saved.list[index].cookie = merged
        cachedAuth = nil
        persistSoon()
    }

    /// A late refusal from the old login mustn't sign the new one out
    func lostSignIn(for expected: Identity) throws {
        guard identity == expected else { throw CancellationError() }
        Self.log.warning("YouTube answered a signed-in request as signed out")
        lost.yield()
    }

    /// Unexpired essential youtube.com and google.com cookies, each name once with YouTube's first, nil without a session cookie
    static func cookieHeader(_ cookies: [HTTPCookie]) -> String? {
        let now = Date.now
        func domain(_ cookie: HTTPCookie) -> String? {
            let host = cookie.domain.trimmingPrefix(".")
            return ["youtube.com", "google.com"].first { HostAllowlist.isHost(host, within: $0) }
        }
        let kept = cookies
            .filter { cookie in
                Self.essentialCookies.contains(cookie.name)
                    && (cookie.expiresDate.map { $0 > now } ?? true)
            }
            .compactMap { cookie in domain(cookie).map { (cookie, $0) } }
            .sorted { $0.1 == "youtube.com" && $1.1 != "youtube.com" }
        var names = Set<String>()
        let pairs = kept.compactMap { cookie, _ in
            names.insert(cookie.name).inserted ? "\(cookie.name)=\(cookie.value)" : nil
        }
        guard !names.isDisjoint(with: sessionCookies) else { return nil }
        return pairs.joined(separator: "; ")
    }

    /// Strips non-essential cookies from an existing header while never emptying a valid session
    static func pruned(_ cookie: String) -> String {
        let kept = pairs(cookie).filter { essentialCookies.contains(String($0.name)) }
        guard kept.contains(where: { sessionCookies.contains(String($0.name)) }) else { return cookie }
        return kept.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// `cookie` pruned to essential names with youtube.com-wide updates and deletions applied, or nil when unchanged
    static func merge(_ cookie: String, setting cookies: [HTTPCookie], now: Date) -> String? {
        let existing = pairs(cookie).map { (name: String($0.name), value: String($0.value)) }
        var jar = existing.filter { Self.essentialCookies.contains($0.name) }
        var changed = jar.count != existing.count
        for new in cookies {
            // Host-only cookies carry the full host, such as music.youtube.com.
            let domainWide = new.domain.lowercased().trimmingPrefix(".") == "youtube.com"
            guard domainWide, !new.name.isEmpty, Self.essentialCookies.contains(new.name) else { continue }
            let deleted = new.value.isEmpty || new.expiresDate.map { $0 <= now } == true
            if deleted {
                let remaining = jar.filter { $0.name != new.name }
                // Never drop the last login cookie, so a session is only ended by sign-out
                if remaining.count != jar.count, remaining.contains(where: { Self.loginCookies.contains($0.name) }) {
                    jar = remaining
                    changed = true
                }
                continue
            }
            if let index = jar.firstIndex(where: { $0.name == new.name }) {
                guard jar[index].value != new.value else { continue }
                jar[index].value = new.value
            } else {
                jar.append((new.name, new.value))
            }
            changed = true
        }
        return changed ? jar.map { "\($0.name)=\($0.value)" }.joined(separator: "; ") : nil
    }

    /// What tells apart the logins `Cookie` headers are for.
    static func login(_ cookie: String) -> Substring? {
        loginCookies.lazy.compactMap { value($0, in: cookie) }.first
    }

    private static func value(_ name: String, in cookie: String) -> Substring? {
        pairs(cookie).first { $0.name == name }?.value
    }

    private static func pairs(_ cookie: String) -> [(name: Substring, value: Substring)] {
        cookie.split(separator: ";").compactMap { pair in
            let pair = pair.trimmingPrefix(" ")
            guard let eq = pair.firstIndex(of: "=") else { return nil }
            return (pair[..<eq], pair[pair.index(after: eq)...])
        }
    }

    private static let sapisidBytes = Array("SAPISID".utf8)
    private static let p1Bytes = Array("__Secure-1PAPISID".utf8)
    private static let p3Bytes = Array("__Secure-3PAPISID".utf8)
    private static let spaceByte: [UInt8] = [UInt8(ascii: " ")]

    /// Per session cookie, `SCHEME <time>_<sha1("<time> <cookie> <origin>")>`, space-separated, SAPISIDHASH falls
    /// back to the 3P cookie.
    static func authorization(cookie: String, origin: String, time: Int) -> String? {
        var cookieCopy = cookie
        var originCopy = origin
        let timeText = String(time)
        var timeCopy = timeText
        return cookieCopy.withUTF8 { bytes in
            var sapisid: Range<Int>?
            var p1: Range<Int>?
            var p3: Range<Int>?
            let count = bytes.count
            var i = 0
            while i < count {
                while i < count, bytes[i] == UInt8(ascii: " ") { i += 1 }
                let nameStart = i
                var eq = -1
                while i < count, bytes[i] != UInt8(ascii: ";") {
                    if eq < 0, bytes[i] == UInt8(ascii: "=") { eq = i }
                    i += 1
                }
                let valueEnd = i
                if eq > nameStart {
                    let nameSlice = bytes[nameStart..<eq]
                    let valueRange = (eq + 1)..<valueEnd
                    if sapisid == nil, nameSlice.elementsEqual(sapisidBytes) {
                        sapisid = valueRange
                    } else if p1 == nil, nameSlice.elementsEqual(p1Bytes) {
                        p1 = valueRange
                    } else if p3 == nil, nameSlice.elementsEqual(p3Bytes) {
                        p3 = valueRange
                    }
                    if sapisid != nil, p1 != nil, p3 != nil { break }
                }
                i += 1
            }
            let primary = sapisid ?? p3
            guard primary != nil || p1 != nil || p3 != nil else { return nil }
            let rawBytes = UnsafeRawBufferPointer(bytes)
            return timeCopy.withUTF8 { timeBuf in
                let rawTime = UnsafeRawBufferPointer(timeBuf)
                return originCopy.withUTF8 { originBuf in
                    let rawOrigin = UnsafeRawBufferPointer(originBuf)
                    var out = ""
                    out.reserveCapacity(192)
                    func appendPart(_ scheme: String, _ range: Range<Int>?) {
                        guard let range else { return }
                        var sha = Insecure.SHA1()
                        sha.update(bufferPointer: rawTime)
                        sha.update(data: spaceByte)
                        sha.update(bufferPointer: UnsafeRawBufferPointer(rebasing: rawBytes[range]))
                        sha.update(data: spaceByte)
                        sha.update(bufferPointer: rawOrigin)
                        let digest = sha.finalize()
                        if !out.isEmpty { out.append(" ") }
                        out.append(scheme)
                        out.append(" ")
                        out.append(timeText)
                        out.append("_")
                        out.append(digest.hex)
                    }
                    appendPart("SAPISIDHASH", primary)
                    appendPart("SAPISID1PHASH", p1)
                    appendPart("SAPISID3PHASH", p3)
                    return out.isEmpty ? nil : out
                }
            }
        }
    }
}
