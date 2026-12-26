import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct PlayerScriptTests {
    /// A store holding a player last checked `age` seconds ago, whose directory the caller removes
    private func savedPlayer(_ id: String, age: TimeInterval) -> (store: FileStore, directory: URL) {
        let directory = URL.temporaryDirectory.appending(path: "ytm-player-\(UUID().uuidString)")
        let store = FileStore(directory: directory)
        store.save(PlayerScript(id: id, signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-age)), to: .player)
        return (store, directory)
    }

    @Test func findsPlayerVersionAndTimestamp() {
        #expect(PlayerScript.playerId(inIframeAPI: #"...trustedScriptURL("https:\/\/www.youtube.com\/s\/player\/67288f35\/www-widgetapi.vflset")"#) == "67288f35")
        #expect(PlayerScript.playerId(inIframeAPI: "nothing here") == nil)
        #expect(PlayerScript.signatureTimestamp(in: Data("x={signatureTimestamp:20744,y:1}".utf8)) == 20744)
        #expect(PlayerScript.signatureTimestamp(in: Data("a={sts:19876}".utf8)) == 19876)
    }

    @Test func checksThePlayerDailyOrSoonerAfterAFailure() {
        let loaded = ContinuousClock.now
        var check = PlayerScripts.Check(checked: loaded)
        let fresh = check.take(at: loaded)
        #expect(!fresh, "just loaded")
        check.suspect = true
        let floor = check.take(at: loaded)
        #expect(!floor, "a failure waits out the floor")

        let first = loaded + PlayerScripts.backoff
        let sooner = check.take(at: first)
        #expect(sooner, "a failure brings it forward")
        let again = check.take(at: first)
        #expect(!again, "only one check at a time")

        let cleared = check.take(at: first + PlayerScripts.backoff)
        #expect(!cleared, "the check cleared the failure")
        let daily = check.take(at: first + PlayerScripts.recheck)
        #expect(daily, "due daily regardless")
    }

    @Test func decodesOlderPlayerScriptWithoutCheckMetadata() throws {
        let legacy = Data(#"{"id":"1234abcd","signatureTimestamp":20744,"code":"x"}"#.utf8)
        let decoded = try JSONDecoder().decode(PlayerScript.self, from: legacy)
        #expect(decoded.id == "1234abcd" && decoded.checkedAt == nil && decoded.iframeEtag == nil)

        let fresh = PlayerScript(id: "1234abcd", signatureTimestamp: 20744, code: "x", checkedAt: Date(timeIntervalSince1970: 1_700_000_000), iframeEtag: "\"abc\"")
        let roundTrip = try JSONDecoder().decode(PlayerScript.self, from: JSONEncoder().encode(fresh))
        #expect(roundTrip.checkedAt == fresh.checkedAt && roundTrip.iframeEtag == "\"abc\"")
    }

    @Test func skipsIframeRecheckWithin24HoursAndRefreshesOnSuspectOrExpiry() async throws {
        let (store, dir) = savedPlayer("0000abcd", age: 3600)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fetchCount = Mutex(0)
        let (checks, markCheck) = AsyncStream.makeStream(of: String.self)
        let scripts = PlayerScripts { _, known, _ in
            fetchCount.withLock { $0 += 1 }
            markCheck.yield(known?.id ?? "none")
            return PlayerScript(id: "1111beef", signatureTimestamp: 20_001, code: "", checkedAt: .now, iframeEtag: "\"e2\"")
        }
        #expect(try await scripts.player(store: store).id == "0000abcd")
        try await Task.sleep(for: .milliseconds(40))
        #expect(fetchCount.withLock { $0 } == 0, "fresh within 24 h skips launch iframe_api recheck")
        // Suspect triggers an immediate refresh on the next player lookup even though checkedAt was < 24 h ago
        await scripts.suspect()
        #expect(try await scripts.player(store: store).id == "0000abcd")
        var iterator = checks.makeAsyncIterator()
        #expect(await iterator.next() == "0000abcd", "refreshed only after suspect")
        #expect(fetchCount.withLock { $0 } == 1)

        // A stale script (>= 24 h old) refreshes immediately on cold launch
        let (staleStore, staleDir) = savedPlayer("0000old1", age: 25 * 3600)
        defer { try? FileManager.default.removeItem(at: staleDir) }
        let (staleChecks, markStale) = AsyncStream.makeStream(of: String.self)
        let staleScripts = PlayerScripts { _, known, _ in
            markStale.yield(known?.id ?? "none")
            return PlayerScript(id: "2222new2", signatureTimestamp: 20_002, code: "", checkedAt: .now)
        }
        #expect(try await staleScripts.player(store: staleStore).id == "0000old1")
        var staleIterator = staleChecks.makeAsyncIterator()
        #expect(await staleIterator.next() == "0000old1", "stale script triggers background recheck on launch")
    }

    @Test func persistsUnreadablePlayerIdsAcrossLaunchesWithCap() {
        let directory = URL.temporaryDirectory.appending(path: "ytm-unreadable-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        for index in 0..<20 {
            store.markUnreadablePlayer(String(format: "%08x", index))
        }
        // Flush queued writes before simulating a fresh launch with a new FileStore
        #expect(store.exists(.playerUnreadable))
        let relaunched = FileStore(directory: directory)
        #expect(!relaunched.isUnreadablePlayer("00000000"), "oldest entries evicted past cap 16")
        #expect(!relaunched.isUnreadablePlayer("00000003"))
        #expect(relaunched.isUnreadablePlayer("00000004"), "most recent 16 entries persisted")
        #expect(relaunched.isUnreadablePlayer("00000013"))
    }

    @Test func unreadablePlayersHoldOnlyForTheBuildThatFoundThem() throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-unreadable-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory, build: "1.0")
        store.markUnreadablePlayer("0000abcd")
        #expect(store.exists(.playerUnreadable))
        #expect(FileStore(directory: directory, build: "1.0").isUnreadablePlayer("0000abcd"))
        #expect(!FileStore(directory: directory, build: "1.1").isUnreadablePlayer("0000abcd"), "an update's trimmer may read it")

        try JSONEncoder().encode(["0000abcd"]).write(to: directory.appending(path: "player-unreadable.json"))
        #expect(!FileStore(directory: directory, build: "1.0").isUnreadablePlayer("0000abcd"), "an unstamped older list is dropped")
    }

    @Test(arguments: [URLError.NetworkUnavailableReason.constrained, .expensive])
    func aRestrictedWarmUpNeitherBacksOffNorFailsPlayback(_ reason: URLError.NetworkUnavailableReason) async throws {
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-ldm-\(UUID().uuidString)"))
        let script = PlayerScript(id: "0000abcd", signatureTimestamp: 20_000, code: "")
        let refused = HTTP.surfaced(URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorNetworkUnavailableReasonKey: reason.rawValue,
        ]))
        let scripts = PlayerScripts { _, _, speculative in
            if speculative { throw refused }
            return script
        }
        await scripts.prepare(store: store)
        #expect(try await scripts.player(store: store).id == "0000abcd", "no back-off from the warm-up's refusal")

        // Any other failure of the warm-up backs off
        let offline = PlayerScripts { _, _, speculative in
            if speculative { throw YTMError.offline }
            return script
        }
        await offline.prepare(store: store)
        await #expect(throws: YTMError.playerUnprepared) { try await offline.player(store: store) }

        // Playback asking while a warm-up is under way is not bound by its refusal
        let (entered, enter) = AsyncStream.makeStream(of: Void.self)
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        let joined = PlayerScripts { _, _, speculative in
            guard speculative else { return script }
            enter.yield()
            for await _ in gate { break }
            throw refused
        }
        let warming = Task { await joined.prepare(store: store) }
        var entries = entered.makeAsyncIterator()
        _ = await entries.next()
        #expect(try await releasingThenPlaying(joined, store: store, release: release).id == "0000abcd")
        await warming.value
    }

    /// Opens the gate and asks in one turn of the actor, which the refused warm-up needs to clear `loading`, so playback joins it
    private func releasingThenPlaying(
        _ scripts: isolated PlayerScripts, store: FileStore, release: AsyncStream<Void>.Continuation
    ) async throws -> PlayerScript {
        release.yield()
        return try await scripts.player(store: store)
    }

    @Test func requestsAlwaysHintHTTP3AndOnlySpeculativePreparesOptOutOfConstrainedLinks() async throws {
        let onDemand = try PlayerScript.makeRequest("https://www.youtube.com/iframe_api", speculative: false)
        let speculative = try PlayerScript.makeRequest("https://www.youtube.com/iframe_api", speculative: true)
        #expect(onDemand.assumesHTTP3Capable && onDemand.allowsConstrainedNetworkAccess)
        #expect(speculative.assumesHTTP3Capable && !speculative.allowsConstrainedNetworkAccess)
        #expect(onDemand.allowsExpensiveNetworkAccess && !speculative.allowsExpensiveNetworkAccess)

        // Suspect-triggered refresh during playback never marks the refresh speculative
        let (store, dir) = savedPlayer("0000abcd", age: 0)
        defer { try? FileManager.default.removeItem(at: dir) }
        let (flags, markFlag) = AsyncStream.makeStream(of: Bool.self)
        let scripts = PlayerScripts { _, _, isSpeculative in
            markFlag.yield(isSpeculative)
            return PlayerScript(id: "1111beef", signatureTimestamp: 20_001, code: "", checkedAt: .now)
        }
        #expect(try await scripts.player(store: store).id == "0000abcd")
        await scripts.suspect()
        #expect(try await scripts.player(store: store).id == "0000abcd")
        var flagIter = flags.makeAsyncIterator()
        #expect(await flagIter.next() == false, "suspect refresh stays allowed on Low Data Mode")

        // Stale saved copy on launch, speculative prepare opts out, on-demand playback stays allowed
        let (staleStore, staleDir) = savedPlayer("0000old1", age: 25 * 3600)
        defer { try? FileManager.default.removeItem(at: staleDir) }
        let (prepFlags, markPrep) = AsyncStream.makeStream(of: Bool.self)
        let prepScripts = PlayerScripts { _, _, isSpeculative in
            markPrep.yield(isSpeculative)
            return PlayerScript(id: "0000old1", signatureTimestamp: 20_000, code: "", checkedAt: .now)
        }
        await prepScripts.prepare(store: staleStore)
        var prepIter = prepFlags.makeAsyncIterator()
        #expect(await prepIter.next() == true, "speculative prepare opts out of constrained networks")

        let (playFlags, markPlay) = AsyncStream.makeStream(of: Bool.self)
        let playScripts = PlayerScripts { _, _, isSpeculative in
            markPlay.yield(isSpeculative)
            return PlayerScript(id: "0000old1", signatureTimestamp: 20_000, code: "", checkedAt: .now)
        }
        _ = try await playScripts.player(store: staleStore)
        var playIter = playFlags.makeAsyncIterator()
        #expect(await playIter.next() == false, "on-demand playback refresh stays allowed on constrained networks")
    }

    @Test func awaitFreshWaitsForSuspectRefreshAndFallsBackOnError() async throws {
        let (store, dir) = savedPlayer("0000abcd", age: 60)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scripts = PlayerScripts { _, _, _ in
            try await Task.sleep(for: .milliseconds(15))
            return PlayerScript(id: "1111beef", signatureTimestamp: 20_001, code: "", checkedAt: .now)
        }
        // Loaded from disk, no check yet
        #expect(try await scripts.player(store: store).id == "0000abcd")
        // 403 marks suspect and awaits the refreshed script on attempt 1
        await scripts.suspect()
        let refreshed = try await scripts.player(store: store, awaitFresh: true)
        #expect(refreshed.id == "1111beef", "403 recovery gets the refreshed script immediately")

        // If the refresh itself fails, awaitFresh falls back to the held script
        let (failingStore, failingDir) = savedPlayer("0000old1", age: 60)
        defer { try? FileManager.default.removeItem(at: failingDir) }
        let failingScripts = PlayerScripts { _, _, _ in throw YTMError(.network, "offline") }
        #expect(try await failingScripts.player(store: failingStore).id == "0000old1")
        await failingScripts.suspect()
        let fallback = try await failingScripts.player(store: failingStore, awaitFresh: true)
        #expect(fallback.id == "0000old1", "keeps the held script when refresh fails")
    }

    @Test func speculativeConstrainedFailurePreservesOverdueRecheckForPlayback() async throws {
        let (store, dir) = savedPlayer("0000old1", age: 25 * 3600)
        defer { try? FileManager.default.removeItem(at: dir) }
        let constrained = HTTP.surfaced(URLError(.notConnectedToInternet, userInfo: [
            NSURLErrorNetworkUnavailableReasonKey: URLError.NetworkUnavailableReason.constrained.rawValue,
        ]))
        let (specFailed, markSpecFailed) = AsyncStream.makeStream(of: Void.self)
        let (playRefreshed, markPlayRefreshed) = AsyncStream.makeStream(of: Void.self)
        let scripts = PlayerScripts { _, _, speculative in
            if speculative {
                markSpecFailed.yield()
                throw constrained
            }
            markPlayRefreshed.yield()
            return PlayerScript(id: "1111new2", signatureTimestamp: 20_001, code: "", checkedAt: .now)
        }
        await scripts.prepare(store: store)
        var specIter = specFailed.makeAsyncIterator()
        _ = await specIter.next()
        // Wait for the speculative task's catch and defer to finish on the actor
        try await Task.sleep(for: .milliseconds(50))

        // Playback immediately refreshes the overdue script rather than waiting out the backoff
        _ = try await scripts.player(store: store, speculative: false)
        var playIter = playRefreshed.makeAsyncIterator()
        _ = await playIter.next()
        #expect(try await scripts.player(store: store, speculative: false, awaitFresh: true).id == "1111new2")
    }

    @Test func cancelledCallerUnwindsImmediatelyWhileSharedFetchFinishes() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-cancel-wait-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        let (entered, markEntered) = AsyncStream.makeStream(of: Void.self)
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        let scripts = PlayerScripts { _, _, _ in
            markEntered.yield()
            for await _ in gate { break }
            return PlayerScript(id: "1111new2", signatureTimestamp: 20_001, code: "", checkedAt: .now)
        }

        let first = Task { try await scripts.player(store: store) }
        var entries = entered.makeAsyncIterator()
        _ = await entries.next()
        let second = Task { try await scripts.player(store: store) }
        try await Task.sleep(for: .milliseconds(15))

        let started = ContinuousClock.now
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(ContinuousClock.now - started < .seconds(2), "cancelled caller unwinds without waiting on the shared fetch")

        release.yield()
        #expect(try await second.value.id == "1111new2", "shared fetch still delivers to remaining callers")
    }
}

@Suite(.serialized) struct PlayerScriptLoadTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<PlayerScriptLoadTests>.session

    @Test func validatesAndClearsIframeETagAcross200And304() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-player-etag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        let iframeBody = Data(#"trustedScriptURL("https:\/\/www.youtube.com\/s\/player\/1234abcd\/www-widgetapi.vflset")"#.utf8)
        let kept = PlayerScript(id: "1234abcd", signatureTimestamp: 20_000, code: "ok", checkedAt: .now, iframeEtag: "\"e1\"")

        Self.stub.reset([
            // 304 with invalid ETag preserves previous ETag
            .init(status: 304, headers: ["ETag": ""], body: Data()),
            // 304 with valid new ETag updates it
            .init(status: 304, headers: ["ETag": "\"e2\""], body: Data()),
            // 200 with matching id and omitted ETag clears stale ETag
            .init(status: 200, headers: [:], body: iframeBody),
            // 200 with matching id and valid ETag sets it
            .init(status: 200, headers: ["ETag": "\"e3\""], body: iframeBody),
        ])

        let after304Invalid = try await PlayerScript.load(store: store, known: kept, session: session)
        #expect(after304Invalid.iframeEtag == "\"e1\"")

        let after304Valid = try await PlayerScript.load(store: store, known: after304Invalid, session: session)
        #expect(after304Valid.iframeEtag == "\"e2\"")

        let after200Omitted = try await PlayerScript.load(store: store, known: after304Valid, session: session)
        #expect(after200Omitted.iframeEtag == nil, "stale ETag cleared when 200 omits ETag")

        let after200Valid = try await PlayerScript.load(store: store, known: after200Omitted, session: session)
        #expect(after200Valid.iframeEtag == "\"e3\"")
    }

    private func reply(_ status: Int = 200, _ body: String = "") -> StubLog.Reply {
        .init(status: status, headers: [:], body: Data(body.utf8))
    }

    private let iframe = #"https:\/\/www.youtube.com\/s\/player\/1234abcd\/www-widgetapi.vflset"#
    private let player = testPlayer.replacing("var helper", with: "var sts={sts:20001};var helper")

    @Test func standsTheDesktopBuildInForAPhoneBuildItCannotUse() async throws {
        for bad in [reply(404), reply(200, "not a player"), reply(200, player.replacing("reverse()", with: "slice()"))] {
            let dir = URL.temporaryDirectory.appending(path: "ytm-player-build-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = FileStore(directory: dir)
            Self.stub.reset([reply(200, iframe), bad, reply(200, player)])
            let script = try await PlayerScript.load(store: store, session: session)
            #expect(script.id == "1234abcd" && script.signatureTimestamp == 20_001)
            #expect(script.code.contains("_guard("), "the lean script is the one kept")
            #expect(store.load(PlayerScript.self, from: .player)?.code == script.code)
            #expect(try await script.solve(n: "abc", signature: nil).n == "cba")
            let paths = Self.stub.seenRequests.withLock { $0.compactMap { $0.url?.path() } }
            #expect(paths == [
                "/iframe_api", "/s/player/1234abcd/player-plasma-ias-phone-en_US.vflset/base.js",
                "/s/player/1234abcd/player_ias.vflset/en_US/base.js",
            ])
            #expect(!store.isUnreadablePlayer("1234abcd"))
        }
    }

    @Test func marksAVersionNoBuildOfWhichCanBeRead() async throws {
        // Older versions have no phone build
        for phone in [reply(404), reply(200, "not a player")] {
            let dir = URL.temporaryDirectory.appending(path: "ytm-player-build-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = FileStore(directory: dir)
            Self.stub.reset([reply(200, iframe), phone, reply(200, "sts:1 not a player")])
            await #expect(throws: YTMError.self) { try await PlayerScript.load(store: store, session: session) }
            #expect(store.isUnreadablePlayer("1234abcd"))
        }
    }

    @Test func neverMarksAVersionOverTheServerOrTheSolver() async throws {
        let stuck = player.replacing("return x.split", with: "throw 1; return x.split")
        for (phone, desktop) in [(reply(500), reply(200, "not a player")), (reply(200, stuck), reply(200, "not a player")), (reply(404), reply(404))] {
            let dir = URL.temporaryDirectory.appending(path: "ytm-player-unsure-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let store = FileStore(directory: dir)
            Self.stub.reset([reply(200, iframe), phone, desktop])
            await #expect(throws: YTMError.self) { try await PlayerScript.load(store: store, session: session) }
            #expect(!store.isUnreadablePlayer("1234abcd"))
        }
    }

    /// Nothing that runs reads `first`, so the lean script would number `second` wrongly
    @Test func keepsTheWholeScriptWhenALeanOneDisagrees() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-player-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let ordered = player
            .replacing("var unused", with: "var count=0;function next(){return ++count}var first=next(),second=next();var unused")
            .replacing("join(\"\")", with: "join(\"\")+second+(x?\"\":first)")
        Self.stub.reset([reply(200, iframe), reply(200, ordered)])
        let script = try await PlayerScript.load(store: FileStore(directory: dir), session: session)
        #expect(try script.code == trimmed(ordered))
        #expect(try await script.solve(n: "abc", signature: nil).n == "cba2")
    }
}
