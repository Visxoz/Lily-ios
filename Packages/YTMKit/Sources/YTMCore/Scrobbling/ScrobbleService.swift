import Foundation
import os
import Security
import Synchronization

/// Last.fm or ListenBrainz. Plays are queued on disk until the service takes them, the session is in the Keychain.
/// When a play counts is the player's to judge.
public actor ScrobbleService {
    public static let lastFM = ScrobbleService(
        name: "Last.fm", client: LastFMAPI.Keys.builtIn.map(Client.lastFM), item: "lastfm.session", file: .scrobbles, store: .shared,
        writesSessionHint: true
    )
    public static let listenBrainz = ScrobbleService(
        name: "ListenBrainz", client: .listenBrainz, item: "listenbrainz.session", file: .listens, store: .shared,
        writesSessionHint: true
    )

    /// Each service's requests, with what they need beyond the account.
    enum Client: Sendable {
        case lastFM(LastFMAPI.Keys)
        case listenBrainz
    }

    /// Last.fm's token lasts an hour, and signing up first can take a while.
    static let pollEvery = Duration.seconds(3)
    static let pollFor = Duration.seconds(20 * 60)
    /// After a failure or a refused play, doubling while the service stays down, so an outage wakes the phone rarely.
    static let retryAfter = Duration.seconds(60)
    static let retryAtMost = Duration.seconds(30 * 60)
    /// "Lily/1.0", as Lily for Windows names itself, plain "Lily" without a version
    static let userAgent = AppRelease.version.map { "Lily/\($0)" } ?? "Lily"

    private static let log = Logger(subsystem: "Lily", category: "Scrobbling")

    public nonisolated let name: String
    /// Nil for Last.fm in a build without its API keys
    private nonisolated let client: Client?
    private let item: String
    private let file: StoreFile
    private let store: FileStore
    private let writesSessionHint: Bool
    private nonisolated let connected: Atomic<Bool>
    // Read on first use rather than at launch, so neither the Keychain nor the disk is touched on the main actor
    private var loadedSession = false
    private var storedSession: Session?
    private lazy var pending = loadPending()
    private var sending = false
    /// After a refused batch, this many go one by one to find the bad play
    private var singles = 0
    /// Bumped on connect and disconnect, so late replies are ignored
    private var generation: UInt64 = 0
    private var retry: Task<Void, Never>?
    private var retryWait = ScrobbleService.retryAfter
    private let revoked: AsyncStream<Void>.Continuation

    /// Yields when the service revokes access, the account is signed out with its plays kept for when it connects
    /// again, one consumer
    public nonisolated let accessRevoked: AsyncStream<Void>

    /// Sends the plays left from an earlier run, skipping Keychain lookup on cold launch when signed out
    init(name: String, client: Client?, item: String, file: StoreFile, store: FileStore, writesSessionHint: Bool = false) {
        self.name = name
        self.client = client
        self.item = item
        self.file = file
        self.store = store
        self.writesSessionHint = writesSessionHint
        let shouldCheck = client != nil && (!writesSessionHint || Self.hasStoredSessionHint(for: item))
        let knownConnected = client != nil && (!writesSessionHint || Self.storedSessionHintIsTrue(for: item))
        connected = Atomic(knownConnected)
        (accessRevoked, revoked) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
        if shouldCheck {
            Task { await self.send() }
        }
    }

    public var username: String? { currentSession()?.name }
    /// Without the build's API keys, Settings offers no Connect for Last.fm
    public nonisolated var isAvailable: Bool { client != nil }
    /// Lock-free mirror of whether this service has a session, letting callers skip now-playing timers when signed out
    public nonisolated var isConnected: Bool { connected.load(ordering: .relaxed) }

    /// Opens Last.fm's approval page, then polls until access is granted
    public func signIn(open: @Sendable (URL) async -> Void) async throws {
        guard case .lastFM(let keys) = client else {
            throw YTMError(.refused, String(localized: "\(name) isn't available in this build."))
        }
        let generation = begin()
        let deadline = ContinuousClock.now + Self.pollFor
        do {
            let (page, token) = try await LastFMAPI.authorise(keys: keys)
            try current(generation)
            await open(page)
            while true {
                do {
                    let session = try await LastFMAPI.session(token: token, keys: keys)
                    try current(generation)
                    connect(session)
                    return
                } catch let failure as Failure where ContinuousClock.now < deadline {
                    switch failure {
                    case .notYetAllowed, .failed: break
                    case .signedOut, .rejected, .invalidKeys: throw failure
                    }
                }
                try current(generation)
                try await Task.sleep(for: Self.pollEvery)
            }
        } catch let failure as Failure {
            throw notConnected(failure)
        }
    }

    /// Checks the ListenBrainz user token from its settings
    public func signIn(token: String) async throws {
        guard case .listenBrainz = client else {
            throw YTMError(.refused, String(localized: "\(name) doesn't sign in with a token."))
        }
        let generation = begin()
        do {
            let session = try await ListenBrainzAPI.validate(token)
            try current(generation)
            connect(session)
        } catch Failure.signedOut {
            throw YTMError(.refused, String(localized: "\(name) didn't accept that token."))
        } catch let failure as Failure {
            throw notConnected(failure)
        }
    }

    /// Forgets the account, or stops waiting for one, dropping a connected account's unsent plays while keeping a
    /// revoked account's plays
    public func signOut() {
        let connected = currentSession() != nil
        end()
        if connected {
            pending.clear()
            store.save(pending, to: file)
        }
    }

    public func nowPlaying(_ track: Track) async {
        guard let session = currentSession(), let client, let play = Play(track, at: .now) else { return }
        let generation = generation
        do {
            try await client.nowPlaying(play, session: session)
        } catch {
            failed(error, generation: generation)
        }
    }

    /// Last.fm only, sent once and dropped on failure, as a missed love isn't worth a queue
    public func love(_ track: Track, _ loved: Bool) async {
        guard case .lastFM(let keys) = client, let session = currentSession(), let play = Play(track, at: .now) else { return }
        let generation = generation
        do {
            try await LastFMAPI.love(play, loved, session: session, keys: keys)
        } catch {
            failed(error, generation: generation)
        }
    }

    /// The Last.fm account's scrobbles in `window`, `progress` given pages read and pages in all
    public func scrobbles(in window: DateInterval, progress: @Sendable (Int, Int) async -> Void) async throws -> ListeningHistory {
        let signedOut = YTMError(.notSignedIn, String(localized: "Connect Last.fm in Settings first."))
        guard case .lastFM(let keys) = client, let user = currentSession()?.name else { throw signedOut }
        do {
            return try await LastFMAPI.scrobbles(of: user, in: window, keys: keys, progress: progress)
        } catch let failure as Failure {
            let error = switch failure {
            case .signedOut: signedOut
            case .invalidKeys: YTMError(.refused, String(localized: "\(name) didn't accept this build's API key."))
            case .notYetAllowed, .rejected, .failed: YTMError(.network, String(localized: "Last.fm couldn't send your scrobbles. Try again later."))
            }
            throw error
        }
    }

    public func scrobble(_ track: Track, startedAt: Date) async {
        guard currentSession() != nil, let play = Play(track, at: startedAt) else { return }
        pending.push(play)
        store.save(pending, to: file)
        send()
    }

    // MARK: - Sending

    private func send() {
        guard !sending, currentSession() != nil, !pending.isEmpty else { return }
        sending = true
        retry?.cancel()
        retry = nil
        Task { await drain() }
    }

    /// Oldest first, until none are left or the service can't take them for now.
    private func drain() async {
        defer { sending = false }
        while let session = currentSession(), let client, !pending.isEmpty {
            let generation = generation
            let batch = pending.batch(one: singles > 0)
            var wait = false
            do {
                for reason in try await client.scrobble(batch, session: session) {
                    Self.log.warning("\(self.name, privacy: .public) ignored a play, \(reason, privacy: .private)")
                }
                if generation == self.generation { sent(batch) }
            } catch Failure.rejected(let message) where generation == self.generation {
                if batch.count > 1 {
                    // One play spoils a batch, so send one by one to find and drop it alone
                    singles = batch.count
                } else {
                    // Waits before the next, so a refusal that isn't about the play costs a play a minute, not all
                    Self.log.warning("\(self.name, privacy: .public) refused a play, \(message, privacy: .private)")
                    sent(batch)
                    wait = true
                }
            } catch {
                failed(error, generation: generation)
                // An earlier account's reply goes straight on to the plays behind it, a revoked account waits for nothing
                wait = generation == self.generation
            }
            if wait {
                retryLater()
                return
            }
        }
    }

    /// Drops `batch`, which the service has taken or refused. Saved only here, so a pass that changes nothing, as
    /// offline, rewrites nothing.
    private func sent(_ batch: [Play]) {
        pending.remove(batch)
        singles = max(singles - 1, 0)
        retryWait = Self.retryAfter
        store.save(pending, to: file)
    }

    /// Nothing else may send the plays until another play counts
    private func retryLater() {
        let wait = retryWait
        retryWait = min(wait * 2, Self.retryAtMost)
        let tolerance = min(wait * 0.1, .seconds(30))
        retry = Task { [weak self] in
            try? await Task.sleep(for: wait, tolerance: tolerance)
            guard !Task.isCancelled else { return }
            await self?.send()
        }
    }

    // MARK: - Account

    /// Starts an attempt to connect, overtaking any other.
    private func begin() -> UInt64 {
        generation += 1
        return generation
    }

    private func connect(_ session: Session) {
        storedSession = session
        loadedSession = true
        Self.write(session, to: item)
        updateSessionHint(true)
        pending.hold(for: session.name)
        store.save(pending, to: file)
        send()
    }

    private func notConnected(_ failure: Failure) -> YTMError {
        Self.log.error("Could not connect \(self.name, privacy: .public), \(String(describing: failure), privacy: .private)")
        return switch failure {
        case .invalidKeys: YTMError(.refused, String(localized: "\(name) didn't accept this build's API key."))
        default: YTMError(.network, String(localized: "Couldn't connect to \(name). Try again in a moment."))
        }
    }

    /// Forgets the account's session, and any reply on its way for it
    private func end() {
        generation += 1
        storedSession = nil
        loadedSession = true
        singles = 0
        retry?.cancel()
        retry = nil
        retryWait = Self.retryAfter
        Self.write(Session?.none, to: item)
        updateSessionHint(false)
    }

    /// Signs out an account whose access was revoked, keeping its plays, replies for an earlier account change nothing
    private func failed(_ error: any Error, generation: UInt64) {
        guard generation == self.generation, let failure = error as? Failure else { return }
        switch failure {
        case .signedOut:
            end()
            revoked.yield()
        case .rejected:
            break
        case .notYetAllowed, .invalidKeys, .failed:
            Self.log.warning("\(self.name, privacy: .public), \(String(describing: failure), privacy: .private)")
        }
    }

    /// Sign-ins end here once cancelled, or overtaken by another sign-in or a sign-out.
    private func current(_ generation: UInt64) throws {
        if generation != self.generation || Task.isCancelled { throw CancellationError() }
    }

    private static func sessionHintKey(for item: String) -> String {
        "lily.scrobble.\(item).hasSession"
    }

    /// Cheap UserDefaults mirror of whether Keychain may hold a session so cold launch skips Mach IPC when signed out
    private static func hasStoredSessionHint(for item: String) -> Bool {
        let key = sessionHintKey(for: item)
        return UserDefaults.standard.object(forKey: key) == nil || UserDefaults.standard.bool(forKey: key)
    }

    /// True only once a session is confirmed in UserDefaults, so a clean install doesn't report connected before checking
    private static func storedSessionHintIsTrue(for item: String) -> Bool {
        UserDefaults.standard.bool(forKey: sessionHintKey(for: item))
    }

    private func updateSessionHint(_ hasSession: Bool) {
        connected.store(hasSession, ordering: .relaxed)
        guard writesSessionHint else { return }
        UserDefaults.standard.set(hasSession, forKey: Self.sessionHintKey(for: item))
    }

    private func currentSession() -> Session? {
        if loadedSession { return storedSession }
        if writesSessionHint, !Self.hasStoredSessionHint(for: item) {
            loadedSession = true
            connected.store(false, ordering: .relaxed)
            return nil
        }
        switch Keychain.read(for: item) {
        case .data(let data):
            let found = try? JSONDecoder().decode(Session.self, from: data)
            storedSession = found
            loadedSession = true
            updateSessionHint(found != nil)
            return found
        case .missing:
            storedSession = nil
            loadedSession = true
            updateSessionHint(false)
            return nil
        case .unavailable:
            // Leave loadedSession false and the hint intact so an unlocked retry finds the session
            return nil
        }
    }

    private func loadPending() -> Pending {
        var pending = store.load(Pending.self, from: file) ?? Pending()
        if let name = currentSession()?.name { pending.hold(for: name) }
        return pending
    }

    private static func write(_ value: (some Encodable)?, to item: String) {
        Keychain.set(value.flatMap { try? JSONEncoder().encode($0) }, for: item)
    }

    /// Not through `HTTP.data`, which fails on the status alone, because the services' 4xx errors say whether to retry
    @concurrent
    static func fetch(_ request: URLRequest, allowsConstrained: Bool = true) async throws -> (Data, Int) {
        let request = try prepared(request, allowsConstrained: allowsConstrained)
        do {
            let (data, response) = try await HTTP.unredirected(request)
            return (data, response.statusCode)
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw Failure.failed(YTMError(error).message)
        }
    }

    static func prepared(_ request: URLRequest, allowsConstrained: Bool = true) throws -> URLRequest {
        guard let url = request.url, HTTP.isAllowed(url) else {
            throw Failure.failed("The app blocked a request to a site it doesn't use.")
        }
        var request = request
        request.timeoutInterval = 20
        request.allowsConstrainedNetworkAccess = allowsConstrained
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }
}

extension Keychain {
    enum ReadResult {
        case data(Data)
        case missing
        case unavailable
    }

    /// Distinguishes a missing item from a locked or temporarily unavailable Keychain
    static func read(for key: String) -> ReadResult {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "Lily",
            kSecAttrAccount: key,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return .data(data)
        }
        return status == errSecItemNotFound ? .missing : .unavailable
    }
}

extension ScrobbleService {
    /// Last.fm's session key or a ListenBrainz token. Neither expires, but either can be revoked (`Failure.signedOut`).
    struct Session: Codable, Sendable {
        var name: String
        var key: String
    }

    struct Play: Codable, Hashable, Sendable {
        var artist: String
        var track: String
        var album: String?
        /// In seconds.
        var duration: Int?
        /// The play's start, in Unix seconds.
        var timestamp: Int64
    }

    enum Failure: Error, Equatable {
        /// The account's access was revoked, or its token refused, so it has to connect again
        case signedOut
        case notYetAllowed
        /// Refused as sent, such as bad parameters or an expired token, so retrying won't help
        case rejected(String)
        /// Last.fm's built-in keys are unknown, suspended or mismatched, plays wait while connecting stops
        case invalidKeys
        /// The service could not be reached or could not answer, try again later
        case failed(String)
    }
}

extension ScrobbleService.Play {
    /// Nil without the artist or title both services refuse a play without.
    init?(_ track: Track, at start: Date) {
        // The first artist, as Last.fm's catalogue lists features in the title rather than as artists.
        artist = track.artists.first?.name ?? ""
        self.track = track.title
        album = track.album?.name
        duration = track.duration
        timestamp = Int64(start.timeIntervalSince1970)
        if artist.isEmpty || self.track.isEmpty { return nil }
    }
}

extension ScrobbleService.Client {
    func nowPlaying(_ play: ScrobbleService.Play, session: ScrobbleService.Session) async throws {
        switch self {
        case .lastFM(let keys): try await LastFMAPI.nowPlaying(play, session: session, keys: keys)
        case .listenBrainz: try await ListenBrainzAPI.nowPlaying(play, session: session)
        }
    }

    /// At most a batch, returns why the service ignored any, which will never be taken, so they go like the others
    func scrobble(_ plays: [ScrobbleService.Play], session: ScrobbleService.Session) async throws -> [String] {
        switch self {
        case .lastFM(let keys):
            return try await LastFMAPI.scrobble(plays, session: session, keys: keys)
        case .listenBrainz:
            try await ListenBrainzAPI.scrobble(plays, session: session)
            return []
        }
    }
}
