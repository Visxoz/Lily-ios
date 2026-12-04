import Foundation
import os

/// googlevideo serves the web client's streams past their first megabyte only with a PO token bound to the video.
/// One BotGuard run mints them for hours, and each outlives it, so the web view runs only while songs need them.
actor POTokens {
    static let shared = POTokens()

    private static let log = Logger(subsystem: "Lily", category: "Streams")
    /// The web page's own key and GenerateIT's, public in every copy of the page
    private static let requestKey = "O43z0dpjhgX20SCx4KAo"
    private static let apiKey = "AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw"
    private static let generate = URL(string: "https://www.youtube.com/api/jnn/v1/GenerateIT")
    /// Rebuilt this long before YouTube says the minter lapses, so no token is refused for its age
    private static let margin: Duration = .seconds(10 * 60)
    /// The web view holds a process, so it goes when no song has wanted a token for this long
    static let idle: Duration = .seconds(5 * 60)
    /// After a failure songs skip the token path this long, four times longer for each failure in a row, so a network
    /// that refuses it costs no build per song
    static let coolOff: Duration = .seconds(60)
    static let maxCoolOff: Duration = .seconds(15 * 60)
    /// Tokens refused this soon after their run was built count as a failure, and a run lasting longer clears them
    private static let trial: Duration = .seconds(10 * 60)
    /// A suspended or hung web view never answers, so songs move on to the other clients after these
    static let buildLimit: Duration = .seconds(30)
    static let mintLimit: Duration = .seconds(10)
    private static let kept = 256

    private struct Minter: Sendable {
        let runtime: BotGuardRuntime
        let built: ContinuousClock.Instant
        let expires: ContinuousClock.Instant
    }

    /// The interpreter's address names its exact build, so a copy serves every run that asks for the same one
    private struct Interpreter: Sendable {
        let url: URL
        let script: String
    }

    private var tokens: [String: (value: String, expires: ContinuousClock.Instant)] = [:]
    private var minter: Minter?
    private var interpreter: Interpreter?
    private var building: Task<Minter, any Error>?
    private var failed: (at: ContinuousClock.Instant, error: any Error)?
    private var failures = 0
    private var closing: Task<Void, Never>?
    /// Moved by `discard`, so a mint under way when tokens were refused keeps nothing
    private var generation = 0

    /// `retrying` once after the system ended the web view's process, which is only seen when it mints nothing
    func token(for videoId: String, retrying: Bool = false) async throws -> String {
        if let token = tokens[videoId], token.expires > .now { return token.value }
        let minter = try await liveMinter()
        let generation = generation
        let runtime = minter.runtime
        let value: String
        do {
            value = try await Self.within(Self.mintLimit) { try await runtime.mint(videoId) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let current = self.minter?.runtime === runtime
            if current { close() }
            guard !retrying, runtime.hasTerminated else {
                // A run that mints nothing cools off too, so it costs no build per song
                if current { fail(error) }
                throw error
            }
            return try await token(for: videoId, retrying: true)
        }
        guard generation == self.generation else { throw BotGuardFailure.refused }
        if ContinuousClock.now - minter.built > Self.trial { failures = 0 }
        // Every token lapses with its run, so a full cache starts afresh rather than being searched
        if tokens.count >= Self.kept { tokens.removeAll(keepingCapacity: true) }
        tokens[videoId] = (value, minter.expires)
        closeWhenIdle()
        return value
    }

    /// Builds a minter ahead of the songs that will need one, closing it again if none does
    func prepare() async {
        _ = try? await liveMinter()
    }

    /// Throws while the token path cools off and `videoId` has no token, so a song skips it before asking the player
    func available(for videoId: String? = nil) throws {
        if let videoId, let token = tokens[videoId], token.expires > .now { return }
        guard let failed, ContinuousClock.now - failed.at < coolingOff else { return }
        throw failed.error
    }

    /// googlevideo refused a token, so none minted by the same run is offered again
    func discard() {
        generation += 1
        tokens.removeAll()
        if let minter, ContinuousClock.now - minter.built < Self.trial { fail(BotGuardFailure.refused) }
        close()
        Self.log.info("PO tokens refused; minting afresh")
    }

    private func liveMinter() async throws -> Minter {
        if let minter, minter.expires > .now, !minter.runtime.hasTerminated { return minter }
        close()
        try available()
        let task = building ?? startBuild()
        // Awaited apart from the build, so a song skipped meanwhile leaves it for the next
        return try await Self.within(Self.buildLimit) { try await task.value }
    }

    /// The build keeps its own outcome, so one no song waits for any more still closes when idle
    private func startBuild() -> Task<Minter, any Error> {
        let task = Task { [interpreter] in
            do {
                let (built, script) = try await Self.within(Self.buildLimit) { try await Self.build(reusing: interpreter) }
                building = nil
                minter = built
                self.interpreter = script
                failed = nil
                closeWhenIdle()
                return built
            } catch {
                // Never cancelled itself, so a cancellation from HTTP mustn't read as a song's
                let failure = error is CancellationError ? URLError(.cancelled) : error
                building = nil
                fail(failure)
                throw failure
            }
        }
        building = task
        return task
    }

    private var coolingOff: Duration {
        min(Self.coolOff * (1 << (2 * min(max(failures - 1, 0), 4))), Self.maxCoolOff)
    }

    private func fail(_ error: any Error) {
        failures += 1
        failed = (.now, error)
    }

    private func close() {
        closing?.cancel()
        closing = nil
        minter = nil
    }

    private func closeWhenIdle() {
        closing?.cancel()
        closing = Task { [weak self] in
            try? await Task.sleep(for: Self.idle)
            guard !Task.isCancelled else { return }
            await self?.close()
        }
    }

    /// `work`'s answer, `.timedOut` past `limit` or `CancellationError`, whichever comes first, never waiting on work
    /// that doesn't end
    static func within<T: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let race = Race<T>()
        let task = Task {
            do { race.end(.success(try await work())) } catch { race.end(.failure(error)) }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            race.end(.failure(BotGuardFailure.timedOut))
        }
        defer {
            task.cancel()
            timer.cancel()
        }
        return try await withTaskCancellationHandler {
            try await race.wait()
        } onCancel: {
            race.end(.failure(CancellationError()))
        }
    }

    /// The page and the web view load together; the page's challenge then runs, and GenerateIT trusts the result
    private static func build(reusing cached: Interpreter?) async throws -> (Minter, Interpreter) {
        let clock = ContinuousClock()
        let started = clock.now
        async let page = challenge(reusing: cached)
        let runtime = await BotGuardRuntime()
        try await runtime.load()
        let (challenge, interpreter) = try await page
        let attestation = try await runtime.snapshot(challenge, interpreter: interpreter.script)
        let (integrity, lifetime) = try await integrityToken(for: attestation)
        try await runtime.startMinter(integrityToken: integrity)
        log.info("BotGuard ready in \(clock.now - started, privacy: .public), minting for \(lifetime, privacy: .public)")
        return (Minter(runtime: runtime, built: started, expires: started + max(lifetime - margin, .seconds(60))), interpreter)
    }

    private static func challenge(reusing cached: Interpreter?) async throws -> (BotGuardChallenge, Interpreter) {
        // A long-standing video's embed page, as any video's challenge serves every other
        guard let address = BotGuardChallenge.page(videoId: "jNQXAC9IVRw") else { throw BotGuardFailure.page }
        var request = URLRequest(url: address)
        request.setValue(Browser.safari, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        request.setValue(InnerTube.consentCookie, forHTTPHeaderField: "Cookie")
        let (html, _) = try await HTTP.data(for: request)
        guard let challenge = BotGuardChallenge(page: String(decoding: html, as: UTF8.self)) else { throw BotGuardFailure.page }
        if let cached, cached.url == challenge.interpreter { return (challenge, cached) }
        var script = URLRequest(url: challenge.interpreter)
        script.setValue(Browser.safari, forHTTPHeaderField: "User-Agent")
        guard let host = challenge.interpreter.host(),
              let body = try await HTTP.body(of: script, allowing: host, limit: 1 << 20)
        else { throw BotGuardFailure.page }
        return (challenge, Interpreter(url: challenge.interpreter, script: String(decoding: body, as: UTF8.self)))
    }

    /// The integrity token in standard base64, and how long YouTube says minting with it lasts
    private static func integrityToken(for attestation: String) async throws -> (String, Duration) {
        guard let generate else { throw BotGuardFailure.page }
        var request = URLRequest(url: generate)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [requestKey, attestation])
        request.allHTTPHeaderFields = [
            "Content-Type": "application/json+protobuf", "X-Goog-Api-Key": apiKey,
            "X-User-Agent": "grpc-web-javascript/0.1", "User-Agent": Browser.safari,
        ]
        let (data, _) = try await HTTP.data(for: request)
        let answer = try JSON(data: data)
        // The token is missing, beside a fallback, when YouTube distrusts the attestation
        guard let token = answer[0].string, !token.isEmpty, let seconds = answer[1].int, seconds > 0 else {
            throw BotGuardFailure.refused
        }
        let standard = token.replacing("-", with: "+").replacing("_", with: "/").replacing(".", with: "=")
        return (standard, .seconds(seconds))
    }
}

/// Hands its waiter the first outcome only, whether it ends before or after the wait begins
private final class Race<T: Sendable>: Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<T, any Error>)
        case ended(Result<T, any Error>)
        case done
    }

    private let state = OSAllocatedUnfairLock(initialState: State.idle)

    func wait() async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let ended = state.withLock { state -> Result<T, any Error>? in
                guard case .ended(let result) = state else {
                    state = .waiting(continuation)
                    return nil
                }
                state = .done
                return result
            }
            if let ended { continuation.resume(with: ended) }
        }
    }

    func end(_ result: Result<T, any Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<T, any Error>? in
            switch state {
            case .idle:
                state = .ended(result)
                return nil
            case .waiting(let continuation):
                state = .done
                return continuation
            case .ended, .done:
                return nil
            }
        }
        waiting?.resume(with: result)
    }
}
