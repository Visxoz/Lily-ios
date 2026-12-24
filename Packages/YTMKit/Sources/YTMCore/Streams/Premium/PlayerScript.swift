import Foundation
import os

/// YouTube's web player for one version, cut down to the code that unscrambles stream URLs.
struct PlayerScript: Codable, Sendable {
    /// The player version, eight hex digits.
    let id: String
    /// The signature timestamp, which player requests must quote.
    let signatureTimestamp: Int
    /// `PlayerTrimmer`'s script.
    let code: String
    /// Wall time `iframe_api` last confirmed this version, nil for files saved by older builds
    var checkedAt: Date? = nil
    /// ETag returned by `iframe_api` so later checks can take a 304
    var iframeEtag: String? = nil

    /// Runs in the solver's warmed context for this script, reused across songs
    func solve(n: String?, signature: String?) async throws -> Solver.Solution {
        try await Solver.solve(code, n: n, signature: signature)
    }

    private static let iframeAPI = "https://www.youtube.com/iframe_api"
    private static let unreadableCap = 16
    /// The phone's build scrambles as the desktop's does in two thirds of the download, which stands in should it change
    private static let builds = ["player-plasma-ias-phone-en_US.vflset", "player_ias.vflset/en_US"]

    /// Inputs the player must change before a new version is trusted, as it is cached until YouTube's next one.
    /// Premium formats always need the signature.
    static let checkN = "abcdefghijklmnop"
    static let checkSignature = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyz"
    static let wrongAnswer = YTMError(.unplayable, String(localized: "YouTube's player didn't unscramble a test URL."))

    /// Whether it changes both check inputs
    func unscrambles() async throws -> Bool {
        try await Self.checked(code) != nil
    }

    /// The script's answer to the check inputs, nil unless it changes both
    private static func checked(_ code: String) async throws -> Solver.Solution? {
        let answer = try await Solver.solve(code, n: checkN, signature: checkSignature)
        return answer.n != checkN && answer.signature != checkSignature ? answer : nil
    }

    /// `known` or the saved script if still current, else fetched and checked
    @concurrent
    static func load(
        store: FileStore, known: PlayerScript? = nil, speculative: Bool = false, session: URLSession = HTTP.api
    ) async throws -> PlayerScript {
        let cached = known ?? store.load(PlayerScript.self, from: .player)
        let iframeRequest = try makeRequest(iframeAPI, speculative: speculative)
        let iframe: Data
        let etag: String?
        switch try await HTTP.conditionalData(for: iframeRequest, etag: cached?.iframeEtag, session: session) {
        case .notModified(let response):
            guard var kept = cached else {
                throw YTMError(.parse, String(localized: "The version of YouTube's player wasn't found."))
            }
            kept.checkedAt = .now
            if let freshEtag = ETagStore.etag(of: response) { kept.iframeEtag = freshEtag }
            store.save(kept, to: .player)
            return kept
        case .modified(let data, let response):
            iframe = data
            etag = ETagStore.etag(of: response)
        }
        guard let id = playerId(inIframeAPI: String(decoding: iframe, as: UTF8.self)) else {
            throw YTMError(.parse, String(localized: "The version of YouTube's player wasn't found."))
        }
        if var kept = cached, kept.id == id {
            kept.checkedAt = .now
            kept.iframeEtag = etag
            store.save(kept, to: .player)
            return kept
        }
        if isUnreadable(id, in: store) { throw YTMError(.parse, String(localized: "This version of YouTube's player can't be read.")) }

        var failure = wrongAnswer
        var isUnreadable = false, isUnsure = false
        for build in builds {
            do {
                var player = try await prepare(id: id, build: build, speculative: speculative, session: session)
                player.iframeEtag = etag
                store.save(player, to: .player)
                return player
            } catch let error as YTMError where error.kind != .network {
                Logger.premium.info("player \(id, privacy: .public): \(build, privacy: .public) failed, \(error.message, privacy: .private)")
                failure = error
                if error.kind == .parse || error == wrongAnswer {
                    isUnreadable = true
                } else if error.status != 404 {
                    // The server, or running out of time or memory, says nothing about the version
                    isUnsure = true
                }
            }
        }
        if isUnreadable, !isUnsure { markUnreadable(id, in: store) }
        throw failure
    }

    /// Fetches one build of a version, cuts it down and checks what is left
    private static func prepare(
        id: String, build: String, speculative: Bool, session: URLSession
    ) async throws -> PlayerScript {
        let clock = ContinuousClock()
        let started = clock.now
        let source = try await fetch("https://www.youtube.com/s/player/\(id)/\(build)/base.js", speculative: speculative, session: session)
        let fetched = clock.now
        guard let timestamp = signatureTimestamp(in: source) else {
            throw YTMError(.parse, String(localized: "The signature timestamp wasn't found in YouTube's player."))
        }
        let trimmer = try PlayerTrimmer([UInt8](source))
        let whole = trimmer.whole
        let trimmed = clock.now
        guard let answer = try await checked(whole) else { throw wrongAnswer }
        let lean = try await lean(trimmer, answering: answer)
        Logger.premium.info("""
            player \(id, privacy: .public): fetched in \(fetched - started, privacy: .public), \
            trimmed from \(source.count >> 10) to \(whole.utf8.count >> 10) KB in \(trimmed - fetched, privacy: .public), \
            checked in \(clock.now - trimmed, privacy: .public), \(lean == nil ? "whole" : "lean", privacy: .public)
            """)
        return PlayerScript(id: id, signatureTimestamp: timestamp, code: lean ?? whole, checkedAt: .now)
    }

    /// The script cut down to what runs, nil unless it gives the whole one's `answer`
    private static func lean(_ trimmer: PlayerTrimmer, answering answer: Solver.Solution) async throws -> String? {
        do {
            let probe = trimmer.probe(n: checkN, signature: checkSignature)
            guard let used = try await Solver.solve(probe, n: checkN, signature: nil).n,
                  let lean = try trimmer.lean(using: used) else { return nil }
            return try await checked(lean) == answer ? lean : nil
        } catch is YTMError {
            return nil
        }
    }

    static func isUnreadable(_ id: String, in store: FileStore) -> Bool {
        store.isUnreadablePlayer(id)
    }

    static func markUnreadable(_ id: String, in store: FileStore) {
        store.markUnreadablePlayer(id, cap: unreadableCap)
    }

    static func playerId(inIframeAPI text: String) -> String? {
        for marker in [#"player\/"#, "player/"] {
            guard let start = text.range(of: marker)?.upperBound else { continue }
            let id = text[start...].prefix(8)
            if id.count == 8, id.allSatisfy(\.isHexDigit) { return String(id) }
        }
        return nil
    }

    private static let timestampMarkers = [Data("signatureTimestamp:".utf8), Data("sts:".utf8)]

    static func signatureTimestamp(in source: Data) -> Int? {
        for marker in timestampMarkers {
            guard let start = source.range(of: marker)?.upperBound else { continue }
            var value = 0
            var count = 0
            var overflow = false
            for byte in source[start...] {
                guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { break }
                let (mul, mulOverflow) = value.multipliedReportingOverflow(by: 10)
                let (sum, addOverflow) = mul.addingReportingOverflow(Int(byte - UInt8(ascii: "0")))
                if mulOverflow || addOverflow {
                    overflow = true
                    break
                }
                value = sum
                count += 1
            }
            if count > 0, !overflow { return value }
        }
        return nil
    }

    static func makeRequest(_ address: String, speculative: Bool = false) throws -> URLRequest {
        guard let url = URL(string: address) else { throw YTMError(.parse, String(localized: "The player's address couldn't be made.")) }
        var request = URLRequest(url: url)
        request.setValue(ClientProfile.browserUserAgent, forHTTPHeaderField: "User-Agent")
        request.assumesHTTP3Capable = true
        if speculative {
            request.allowsConstrainedNetworkAccess = false
            request.allowsExpensiveNetworkAccess = false
        }
        return request
    }

    private static func fetch(_ address: String, speculative: Bool, session: URLSession) async throws -> Data {
        let request = try makeRequest(address, speculative: speculative)
        guard let source = try await HTTP.body(of: request, session: session, sameHost: true, limit: 16 << 20) else { throw YTMError(status: 413) }
        return source
    }
}

/// Shared by every song, paused after a failure so a broken player isn't fetched for each
/// Checked daily, or once a Premium stream fails, as an old player fails once YouTube moves on
actor PlayerScripts {
    static let shared = PlayerScripts()

    /// Also the floor before a failing Premium stream has the player checked again.
    static let backoff: Duration = .seconds(10 * 60)
    static let recheck: Duration = .seconds(24 * 60 * 60)

    private struct Loading {
        let id: UInt64
        let speculative: Bool
    }

    private var current: (script: PlayerScript, check: Check)?
    /// Callers await it only while no player is known.
    private var loading: Loading?
    private var loads: [UInt64: [UInt64: CheckedContinuation<PlayerScript, any Error>]] = [:]
    private var nextLoadID: UInt64 = 0
    private var nextWaiterID: UInt64 = 0
    private var failed: ContinuousClock.Instant?
    /// A stand-in for `PlayerScript.load` in tests.
    private let fetch: @Sendable (FileStore, PlayerScript?, Bool) async throws -> PlayerScript

    init() {
        fetch = { try await PlayerScript.load(store: $0, known: $1, speculative: $2) }
    }

    init(fetch: @escaping @Sendable (FileStore, PlayerScript?, Bool) async throws -> PlayerScript) {
        self.fetch = fetch
    }

    /// Speculative warm-up ahead of playback, staying off constrained networks unless the held script is suspect
    func prepare(store: FileStore) async {
        _ = try? await player(store: store, speculative: true)
    }

    func player(store: FileStore, speculative: Bool = false, awaitFresh: Bool = false) async throws -> PlayerScript {
        let now = ContinuousClock.now
        let backingOff = failed.map { now - $0 < Self.backoff } ?? false
        if let script = current?.script {
            let wasSuspect = current?.check.suspect == true
            // A known script keeps solving while a newer one is fetched, so no song waits for the recheck
            if loading == nil, !backingOff, let previousCheck = current?.check, current?.check.take(at: now) == true {
                let isSpeculative = speculative && !wasSuspect
                refresh(store: store, speculative: isSpeculative, previousCheck: isSpeculative ? previousCheck : nil)
            }
            if awaitFresh, let active = loading {
                return try await awaitRefresh(active, store: store, speculative: speculative, fallback: script)
            }
            return script
        }
        // At launch a fresh saved script skips checking iframe_api until its 24 h TTL expires or a stream fails
        if loading == nil, let saved = store.load(PlayerScript.self, from: .player) {
            let remaining = Duration.left(of: Self.recheck, since: saved.checkedAt, now: .now)
            if remaining > .zero {
                current = (saved, Check(checked: now - (Self.recheck - remaining), fromDisk: true))
            } else {
                let overdueCheck = Check(checked: now - Self.recheck, fromDisk: true)
                current = (saved, Check(checked: now - Self.recheck + Self.backoff, fromDisk: true))
                if !backingOff {
                    refresh(store: store, speculative: speculative, previousCheck: speculative ? overdueCheck : nil)
                }
            }
            if awaitFresh, !backingOff {
                let active = loading ?? refresh(store: store, speculative: speculative)
                return try await awaitRefresh(active, store: store, speculative: speculative, fallback: saved)
            }
            return saved
        }
        if backingOff {
            throw YTMError.playerUnprepared
        }
        guard let active = loading else {
            return try await wait(for: refresh(store: store, speculative: speculative).id)
        }
        do {
            return try await wait(for: active.id)
        } catch is CancellationError {
            throw CancellationError()
        } catch where active.speculative && !speculative && Self.isConstrained(error) {
            // Playback can use a link the warm-up had to skip
            return try await player(store: store)
        }
    }

    /// Waits for an in-flight player refresh during 403 recovery, falling back to the held script if the check fails
    private func awaitRefresh(
        _ active: Loading,
        store: FileStore, speculative: Bool, fallback: PlayerScript
    ) async throws -> PlayerScript {
        do {
            let fresh = try await wait(for: active.id)
            try Task.checkCancellation()
            return fresh
        } catch is CancellationError {
            throw CancellationError()
        } catch where active.speculative && !speculative && Self.isConstrained(error) {
            let retry = if let existing = loading, !existing.speculative {
                existing
            } else {
                refresh(store: store, speculative: false)
            }
            return try await awaitRefresh(retry, store: store, speculative: false, fallback: fallback)
        } catch {
            try Task.checkCancellation()
            return current?.script ?? fallback
        }
    }

    private static func isConstrained(_ error: any Error) -> Bool {
        (error as? YTMError)?.constrained == true
    }

    /// Lets one caller cancel its wait without aborting the shared fetch for others
    private func wait(for loadID: UInt64) async throws -> PlayerScript {
        try Task.checkCancellation()
        nextWaiterID &+= 1
        let waiterID = nextWaiterID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Still on the actor, so neither finish nor cancelWaiter can run before registration
                guard loads[loadID] != nil else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                loads[loadID]?[waiterID] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(loadID: loadID, waiterID: waiterID) }
        }
    }

    private func cancelWaiter(loadID: UInt64, waiterID: UInt64) {
        guard let waiter = loads[loadID]?.removeValue(forKey: waiterID) else { return }
        waiter.resume(throwing: CancellationError())
    }

    /// The task can't run before `loading` is set, as the actor is busy until this returns.
    @discardableResult
    private func refresh(store: FileStore, speculative: Bool, previousCheck: Check? = nil) -> Loading {
        let known = current?.script
        nextLoadID &+= 1
        let id = nextLoadID
        loads[id] = [:]
        Task {
            let result: Result<PlayerScript, any Error>
            do {
                // Passing `known` spares decoding it from disk
                let script = try await fetch(store, known, speculative)
                if let old = current?.script.id, old != script.id {
                    Logger.premium.info("player \(script.id, privacy: .public) replaces \(old, privacy: .public)")
                } else if current != nil {
                    Logger.premium.debug("the Premium player \(script.id, privacy: .public) is still current")
                }
                // A recheck keeps its claim's time and any failure since, which asks for the next one sooner.
                // The saved script's check starts the 24 h clock afresh once YouTube's version is confirmed.
                current = (script, current.flatMap { $0.check.fromDisk ? nil : $0.check } ?? Check(checked: .now))
                failed = nil
                result = .success(script)
            } catch {
                // A network restriction tells us nothing about the player, restore the overdue check for playback
                if speculative && Self.isConstrained(error) {
                    if loading?.id == id, let previousCheck, current?.script.id == known?.id {
                        var restored = previousCheck
                        if current?.check.suspect == true { restored.suspect = true }
                        current?.check = restored
                    }
                } else {
                    failed = .now
                }
                Logger.premium.error("could not prepare the player, \(error.localizedDescription, privacy: .private)")
                result = .failure(error)
            }
            if loading?.id == id { loading = nil }
            if let waiters = loads.removeValue(forKey: id) {
                for waiter in waiters.values { waiter.resume(with: result) }
            }
        }
        let started = Loading(id: id, speculative: speculative)
        loading = started
        return started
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
        /// The script saved last launch, not yet checked against YouTube's this session.
        var fromDisk = false

        /// Due daily, immediately on suspect for a script loaded from disk, or after the floor once suspect.
        mutating func take(at now: ContinuousClock.Instant) -> Bool {
            let age = now - checked
            guard age >= PlayerScripts.recheck || (suspect && (fromDisk || age >= PlayerScripts.backoff)) else { return false }
            checked = now
            suspect = false
            fromDisk = false
            return true
        }
    }
}

extension Logger {
    /// What the Premium path did, for Console, never cookies or URLs
    package static let premium = Logger(subsystem: "Lily", category: "Premium")
}
