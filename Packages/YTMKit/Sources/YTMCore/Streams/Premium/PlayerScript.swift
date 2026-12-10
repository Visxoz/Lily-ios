import Foundation
import os
import Synchronization

/// YouTube's web player for one version, cut down to the code that unscrambles stream URLs.
struct PlayerScript: Codable, Sendable {
    /// The player version, eight hex digits.
    let id: String
    /// The signature timestamp, which player requests must quote.
    let signatureTimestamp: Int
    /// `PlayerTrimmer`'s script.
    let code: String

    /// Runs in the solver's warmed context for this script, reused across songs
    func solve(n: String?, signature: String?) async throws -> Solver.Solution {
        try await Solver.solve(code, n: n, signature: signature)
    }

    private static let iframeAPI = "https://www.youtube.com/iframe_api"
    /// A version this build can't read, not refetched until relaunch
    private static let unreadable = Mutex<String?>(nil)

    /// Inputs the player must change before a new version is trusted, as it is cached until YouTube's next one.
    /// Premium formats always need the signature.
    static let checkN = "abcdefghijklmnop"
    static let checkSignature = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz"
    static let wrongAnswer = YTMError(.unplayable, String(localized: "YouTube's player didn't unscramble a test URL."))

    /// Whether it changes both check inputs
    func unscrambles() async throws -> Bool {
        let check = try await solve(n: Self.checkN, signature: Self.checkSignature)
        return check.n != Self.checkN && check.signature != Self.checkSignature
    }

    /// `known` or the saved script if still current, else fetched and checked
    @concurrent
    static func load(store: FileStore, known: PlayerScript? = nil) async throws -> PlayerScript {
        let iframe = try await fetch(iframeAPI)
        guard let id = playerId(inIframeAPI: String(decoding: iframe, as: UTF8.self)) else {
            throw YTMError(.parse, String(localized: "The version of YouTube's player wasn't found."))
        }
        if let cached = known ?? store.load(PlayerScript.self, from: .player), cached.id == id { return cached }
        if unreadable.withLock({ $0 == id }) { throw YTMError(.parse, String(localized: "This version of YouTube's player can't be read.")) }

        let clock = ContinuousClock()
        let started = clock.now
        let source = try await [UInt8](fetch("https://www.youtube.com/s/player/\(id)/player_ias.vflset/en_US/base.js"))
        let fetched = clock.now
        let player: PlayerScript
        do {
            guard let timestamp = signatureTimestamp(in: source) else {
                throw YTMError(.parse, String(localized: "The signature timestamp wasn't found in YouTube's player."))
            }
            player = PlayerScript(id: id, signatureTimestamp: timestamp, code: try PlayerTrimmer.trim(source))
        } catch {
            unreadable.withLock { $0 = id }
            throw error
        }
        let trimmed = clock.now
        // A throw may be time or memory, so only a wrong answer marks the version
        guard try await player.unscrambles() else {
            unreadable.withLock { $0 = id }
            throw wrongAnswer
        }
        Logger.premium.info("""
            player \(id, privacy: .public): fetched in \(fetched - started, privacy: .public), \
            trimmed from \(source.count >> 10) to \(player.code.utf8.count >> 10) KB in \(trimmed - fetched, privacy: .public)
            """)
        store.save(player, to: .player)
        return player
    }

    static func playerId(inIframeAPI text: String) -> String? {
        for marker in [#"player\/"#, "player/"] {
            guard let start = text.range(of: marker)?.upperBound else { continue }
            let id = text[start...].prefix(8)
            if id.count == 8, id.allSatisfy(\.isHexDigit) { return String(id) }
        }
        return nil
    }

    static func signatureTimestamp(in source: [UInt8]) -> Int? {
        for marker in ["signatureTimestamp:", "sts:"] {
            guard let start = source.firstRange(of: Array(marker.utf8))?.upperBound else { continue }
            let digits = source[start...].prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
            if let value = Int(String(decoding: digits, as: UTF8.self)) { return value }
        }
        return nil
    }

    private static func fetch(_ address: String) async throws -> Data {
        guard let url = URL(string: address) else { throw YTMError(.parse, String(localized: "The player's address couldn't be made.")) }
        var request = URLRequest(url: url)
        request.setValue(ClientProfile.browserUserAgent, forHTTPHeaderField: "User-Agent")
        return try await HTTP.data(for: request).0
    }
}

/// Shared by every song, paused after a failure so a broken player isn't fetched for each
/// Checked hourly, or once a Premium stream fails, as an old player fails once YouTube moves on
actor PlayerScripts {
    static let shared = PlayerScripts()

    /// Also the floor before a failing Premium stream has the player checked again.
    static let backoff: Duration = .seconds(10 * 60)
    static let recheck: Duration = .seconds(60 * 60)

    private var current: (script: PlayerScript, check: Check)?
    /// Callers await it only while no player is known.
    private var loading: Task<PlayerScript, any Error>?
    private var failed: ContinuousClock.Instant?
    /// A stand-in for `PlayerScript.load` in tests.
    private let fetch: @Sendable (FileStore, PlayerScript?) async throws -> PlayerScript

    init(
        fetch: @escaping @Sendable (FileStore, PlayerScript?) async throws -> PlayerScript = {
            try await PlayerScript.load(store: $0, known: $1)
        }
    ) {
        self.fetch = fetch
    }

    func player(store: FileStore) async throws -> PlayerScript {
        let now = ContinuousClock.now
        let backingOff = failed.map { now - $0 < Self.backoff } ?? false
        if let script = current?.script {
            // A known script keeps solving while a newer one is fetched, so no song waits for the recheck.
            if loading == nil, !backingOff, current?.check.take(at: now) == true { refresh(store: store) }
            return script
        }
        // At launch the saved script plays the first song while YouTube's version is checked, a stale one costs that
        // song Premium at worst as its failure retries free, a failed check is due again after the back-off not an hour
        if loading == nil, let saved = store.load(PlayerScript.self, from: .player) {
            current = (saved, Check(checked: now - Self.recheck + Self.backoff, fromDisk: true))
            if !backingOff { refresh(store: store) }
            return saved
        }
        if backingOff {
            throw YTMError.playerUnprepared
        }
        return try await (loading ?? refresh(store: store)).value
    }

    /// The task can't run before `loading` is set, as the actor is busy until this returns.
    @discardableResult
    private func refresh(store: FileStore) -> Task<PlayerScript, any Error> {
        let known = current?.script
        let task = Task {
            defer { loading = nil }
            do {
                // Passing `known` spares decoding it from disk
                let script = try await fetch(store, known)
                if let old = current?.script.id, old != script.id {
                    Logger.premium.info("player \(script.id, privacy: .public) replaces \(old, privacy: .public)")
                } else if current != nil {
                    Logger.premium.debug("the Premium player \(script.id, privacy: .public) is still current")
                }
                // A recheck keeps its claim's time and any failure since, which asks for the next one sooner.
                // The saved script's back-dated check starts the hour afresh once YouTube's version is known.
                current = (script, current.flatMap { $0.check.fromDisk ? nil : $0.check } ?? Check(checked: .now))
                failed = nil
                return script
            } catch {
                failed = .now
                Logger.premium.error("could not prepare the player: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
        loading = task
        return task
    }

    /// A Premium stream failed, which an outdated player can cause, so it is checked sooner.
    func suspect() {
        current?.check.suspect = true
    }

    /// When the held player is due a check against YouTube's current one.
    struct Check {
        /// Loaded or last checked.
        var checked: ContinuousClock.Instant
        /// A Premium stream failed since.
        var suspect = false
        /// The script saved last launch, not yet checked against YouTube's.
        var fromDisk = false

        /// Due hourly, or after the floor once suspect, claiming it so only one runs and a failed check waits for the
        /// next.
        mutating func take(at now: ContinuousClock.Instant) -> Bool {
            let age = now - checked
            guard age >= PlayerScripts.recheck || (suspect && age >= PlayerScripts.backoff) else { return false }
            checked = now
            suspect = false
            return true
        }
    }
}

extension Logger {
    /// What the Premium path did, for Console; never cookies or URLs.
    package static let premium = Logger(subsystem: "Lily", category: "Premium")
}
