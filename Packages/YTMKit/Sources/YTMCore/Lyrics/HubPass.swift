import Foundation
import Synchronization

/// A pass got by Cloudflare's check, as the hub's JWT good for a day from one address, kept in the Keychain and
/// renewed in the background.
actor HubPass {
    static let shared = HubPass()

    struct Saved: Codable, Equatable, Sendable {
        /// Named `jwt` still, so a pass kept before stays readable
        var jwt: String
        var issued: Date
        var expiry: Date
    }

    /// After a check that didn't pass, or a pass refused at once, so a failing check isn't run song after song.
    private static let backOff = Duration.seconds(15 * 60)

    /// Stored in a lock so launch registers the check right away with no actor hop
    private nonisolated let checkState = Mutex<(@Sendable () async -> LyricsHub.Check)?>(nil)
    /// Until when a song asked without a pass while one was on its way, as a site's hold, read with no actor hop
    private nonisolated let missedUntil = Mutex<ContinuousClock.Instant?>(nil)
    /// A renewal's longest, past which one hanging outside the check's own limit is neither awaited nor marks songs
    private static let defaultRenewalLimit = Duration.seconds(60)
    private let persists: Bool
    private let key: String
    /// Where the pass is spent, no check run while it's on hold
    private let host: String
    private let renewalLimit: Duration
    /// Renewing no earlier than this before expiry, so a long pass whose every check wants a tap is used for its life
    private let renewWithin: Duration?
    /// Whether a check the listener put off holds until `forget`; else it's taken as wanting a tap
    private let declinable: Bool
    /// After an exchange that couldn't reach the server
    private let unreachableBackOff: Duration
    /// The most that passes refused at once in a row back off, doubling from `backOff`
    private let longestBackOff: Duration
    /// The least between a check that passed and the next, so a server refusing each pass can't run checks back to back
    private let checkGap: Duration
    private var refusals = 0
    /// Exchanges in a row that didn't reach the server, the second on waiting out `checkGap` as a refusal would
    private var unreached = 0
    /// Nil when the server turns the token down, throwing when it couldn't be reached
    private let exchange: @Sendable (String) async throws -> Saved?
    private lazy var saved: Saved? = persists ? Keychain.data(for: key).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } : nil
    private var renewal: Task<Void, Never>?
    private var renewalID: UInt64 = 0
    private var renewalWaiters: [UInt64: AsyncStream<Never>.Continuation] = [:]
    private var nextWaiterID: UInt64 = 0
    private var renewalDeadline = ContinuousClock.now
    private var retryAfter = ContinuousClock.now
    private var lastMiss = Miss.checking

    /// Why there's no pass, for the user to see
    enum Miss: Equatable, Sendable {
        case checking, needsTap, declined, refused, unreachable
        case failed(LyricsHub.Check.Failure)
    }

    /// The answer to `send`, nil for any failure but the server not being reached, which is thrown
    static func reaching(_ send: () async throws -> Data?) async throws -> Data? {
        do {
            return try await send()
        } catch let error as URLError {
            throw error
        } catch let error as YTMError where error.kind == .network && error != .unreadable {
            // A garbled answer came from the server, so it backs off as a refusal would
            throw error
        } catch {
            return nil
        }
    }

    init(
        persists: Bool = true,
        key: String = "lyricsHubPass",
        host: String = LyricsHub.host,
        renewalLimit: Duration = HubPass.defaultRenewalLimit,
        renewWithin: Duration? = nil,
        declinable: Bool = false,
        unreachableBackOff: Duration = HubPass.backOff,
        longestBackOff: Duration = HubPass.backOff,
        checkGap: Duration = .zero,
        exchange: @escaping @Sendable (String) async throws -> Saved? = HubPass.pass
    ) {
        self.persists = persists
        self.key = key
        self.host = host
        self.renewalLimit = renewalLimit
        self.renewWithin = renewWithin
        self.declinable = declinable
        self.unreachableBackOff = unreachableBackOff
        self.longestBackOff = longestBackOff
        self.checkGap = checkGap
        self.exchange = exchange
    }

    nonisolated func use(_ check: @escaping @Sendable () async -> LyricsHub.Check) {
        checkState.withLock { $0 = check }
    }

    /// Whether lyrics fetched since `start` went without the hub while a pass was on its way, so aren't final
    nonisolated func missed(since start: ContinuousClock.Instant) -> Bool {
        missedUntil.withLock { $0.map { $0 > start } ?? false }
    }

    /// The pass, waiting up to `limit` for one on its way and never longer, however long the check runs
    func pass(within limit: Duration) async -> String? {
        guard !Task.isCancelled else { return nil }
        if let jwt = valid, let saved {
            if Self.renewsEarly(saved, now: .now, within: renewWithin) { renew() }
            return jwt
        }
        renew()
        guard renewing else { return nil }
        let (ended, end) = AsyncStream<Never>.makeStream()
        let waiterID = nextWaiterID
        nextWaiterID &+= 1
        renewalWaiters[waiterID] = end
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.finish()
        }
        defer {
            timer.cancel()
            renewalWaiters.removeValue(forKey: waiterID)?.finish()
        }
        // Also ends when the caller is cancelled
        for await _ in ended {}
        guard !Task.isCancelled else { return nil }
        if let valid { return valid }
        noteMiss()
        return nil
    }

    /// Renewed by a song asking in its last tenth, or within `within` of expiry if that's later, so none finds it lapsed
    static func renewsEarly(_ pass: Saved, now: Date, within: Duration? = nil) -> Bool {
        let tenth = pass.expiry.timeIntervalSince(pass.issued) / 10
        let early = within.map { min(tenth, Double($0.components.seconds)) } ?? tenth
        return pass.expiry.timeIntervalSince(now) < early
    }

    private var valid: String? {
        saved.flatMap { $0.expiry.timeIntervalSinceNow > 60 ? $0.jwt : nil }
    }

    /// Drops the pass, from the Keychain too, as when its feature is turned off, and ends a renewal under way so it
    /// can't store one after
    func forget() {
        abandonRenewal()
        lastMiss = .checking
        refusals = 0
        unreached = 0
        // Turned back on, a check runs at once rather than after a back-off from before
        retryAfter = .now
        store(nil)
    }

    /// The hub refused `jwt`, as it does once the phone's address changes.
    func refused(_ jwt: String) {
        guard let refused = saved, refused.jwt == jwt else { return }
        if refused.issued.timeIntervalSinceNow > -60 {
            refusals += 1
            retryAfter = .now + min(Self.backOff * (1 << min(refusals - 1, 8)), longestBackOff)
        } else {
            refusals = 0
        }
        // So the status says why nothing runs, never undoing a put-off check
        if lastMiss != .declined, ContinuousClock.now < retryAfter { lastMiss = .refused }
        store(nil)
        renew()
        noteMiss()
    }

    /// Only while a renewal runs, in back-off what was fetched stands, else a failing check would refetch every play
    private func noteMiss() {
        guard renewing else { return }
        let deadline = renewalDeadline
        missedUntil.withLock { $0 = deadline }
    }

    private var renewing: Bool {
        renewal != nil && ContinuousClock.now < renewalDeadline
    }

    private func renew() {
        let now = ContinuousClock.now
        if renewal != nil {
            guard now >= renewalDeadline else { return }
            // Abandon a hung renewal so later songs can start a fresh check
            abandonRenewal()
        }
        // Not while the hub is on hold, no pass could be had
        guard now >= retryAfter, lastMiss != .declined,
              let check = checkState.withLock({ $0 }), !ThirdParty.shared.isHeld(host) else { return }
        renewalID &+= 1
        let id = renewalID
        renewalDeadline = now + renewalLimit
        renewal = Task {
            let outcome = await check()
            var fresh = Result<Saved?, any Error>.success(nil)
            if case .passed(let token) = outcome {
                do { fresh = .success(try await exchange(token)) } catch { fresh = .failure(error) }
            }
            finishRenewal(id: id, outcome: outcome, fresh: fresh)
        }
    }

    /// Cancels the renewal under way, its answer no longer taken
    private func abandonRenewal() {
        renewalID &+= 1
        renewal?.cancel()
        renewal = nil
        wakeWaiters()
    }

    func miss() -> Miss {
        renewing ? .checking : lastMiss
    }

    private func finishRenewal(id: UInt64, outcome: LyricsHub.Check, fresh: Result<Saved?, any Error>) {
        guard id == renewalID else { return }
        renewal = nil
        let now = ContinuousClock.now
        if case .failure = fresh {
            lastMiss = .unreachable
            unreached += 1
            retryAfter = now + (unreached > 1 ? max(unreachableBackOff, checkGap) : unreachableBackOff)
        } else if case .success(let fresh?) = fresh {
            store(fresh)
            unreached = 0
            retryAfter = now + checkGap
            lastMiss = .checking
        } else if outcome == .skipped {
            lastMiss = .checking
        } else {
            // A passed check with no pass is the server turning its token down
            lastMiss = switch outcome {
            case .passed: .refused
            case .needsTap: .needsTap
            case .declined: declinable ? .declined : .needsTap
            case .failed(let failure): .failed(failure)
            case .skipped: .checking
            }
            if case .passed = outcome { unreached = 0 }
            retryAfter = now + Self.backOff
        }
        // In-flight lookups started before a background skip stay provisional
        missedUntil.withLock { $0 = outcome == .skipped ? max($0 ?? now, now) : $0.map { min($0, now) } }
        wakeWaiters()
    }

    private func wakeWaiters() {
        let waiters = renewalWaiters
        renewalWaiters.removeAll()
        for waiter in waiters.values { waiter.finish() }
    }

    private func store(_ pass: Saved?) {
        saved = pass
        guard persists else { return }
        Keychain.set(pass.flatMap { try? JSONEncoder().encode($0) }, for: key)
    }

    private static func pass(_ token: String) async throws -> Saved? {
        guard let url = URL(string: "https://\(LyricsHub.host)/verify-turnstile"),
              let body = try? JSONSerialization.data(withJSONObject: ["token": token])
        else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        guard let data = try await reaching({ try await LyricsSite.send(request) }), let jwt = (try? JSON(data: data))?["jwt"].string
        else { return nil }
        return Saved(jwt: jwt)
    }
}

extension HubPass.Saved {
    // Kept out of the struct body so the memberwise init stays available
    /// Nil unless the JWT says when it was issued and when it lapses.
    init?(jwt: String) {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        guard let data = Data(base64URLEncoded: parts[1]), let claims = try? JSON(data: data),
              let issued = claims["iat"].double, let expiry = claims["exp"].double
        else { return nil }
        self.init(jwt: jwt, issued: Date(timeIntervalSince1970: issued), expiry: Date(timeIntervalSince1970: expiry))
    }
}
