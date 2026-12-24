import Foundation
import Synchronization
import Testing
@testable import YTMCore

/// A miniature player shaped like YouTube's, with code the scrambler does not need.
private let testPlayer = #"""
var _yt_player={};(function(g){var window=this;
var helper = function(x) { return x.split("").reverse().join(""); };
var unused = function() { return 42; };
function Url(base) { this.params = {}; }
Url.prototype.set = function(k, v) { this.params[k] = v; };
Url.prototype.get = function(k) { return this.params[k]; };
Url.prototype.clone = function() { return this; };
Url.prototype.unscramble = function() { if (this.params.n) this.params.n = helper(this.params.n); if (this.params.s) this.params.s = encodeURIComponent(helper(decodeURIComponent(this.params.s))); };
var marker = { mark: function() {} };
g.make = function(base, key, value) { marker.mark("alr", "yes"); var u = new Url(base); if (value !== undefined) u.set(key, value); return u; };
g.other = function() { return unused(); };
init();
})(_yt_player);
"""#

private func trimmed(_ player: String) throws -> String {
    try PlayerTrimmer(Array(player.utf8)).whole
}

@Suite struct JSTokenizerTests {
    private func tokens(_ source: String) throws -> [(JSToken.Kind, String)] {
        let bytes = Array(source.utf8)
        var tokenizer = JSTokenizer(bytes)
        var out: [(JSToken.Kind, String)] = []
        while true {
            let token = try tokenizer.next()
            if token.kind == .end { return out }
            out.append((token.kind, String(decoding: bytes[token.start..<token.end], as: UTF8.self)))
        }
    }

    @Test func tellsRegularExpressionsFromDivision() throws {
        let kinds = try tokens(#"a = b / c / d; e = /x\/y[/]/g.test(f); h = (i) / 2; j = [1] / 3; return /k/"#)
            .filter { $0.0 == .regex || $0.1 == "/" }
        #expect(kinds.map(\.1) == ["/", "/", #"/x\/y[/]/g"#, "/", "/", "/k/"])
        #expect(kinds.map(\.0) == [.punctuator, .punctuator, .regex, .punctuator, .punctuator, .regex])
    }

    @Test func nestsTemplateLiterals() throws {
        let kinds = try tokens("`a${ `b${c}` + {d: 1}.d }e`").map(\.0)
        #expect(kinds == [
            .templateHead, .templateHead, .identifier, .templateTail, .punctuator,
            .punctuator, .identifier, .punctuator, .number, .punctuator, .punctuator, .identifier, .templateTail,
        ])
    }

    @Test func skipsStringsAndComments() throws {
        let words = try tokens(#"a /* } \n */ "b\"}" // c }"# + "\n'd\\'' e").map(\.1)
        #expect(words == ["a", #""b\"}""#, #"'d\''"#, "e"])
    }

    @Test func marksLineBreaks() throws {
        var tokenizer = JSTokenizer(Array("a /* \n */ b c".utf8))
        let breaks = try (0..<3).map { _ in try tokenizer.next().newlineBefore }
        #expect(breaks == [false, true, false])
    }

    @Test func tellsATemplatesBracesFromABlocks() throws {
        let found = try tokens("`a${ {b: `${c}`} }d${e}` / 2")
        #expect(found.map(\.0) == [
            .templateHead, .punctuator, .identifier, .punctuator, .templateHead, .identifier, .templateTail, .punctuator,
            .templateMiddle, .identifier, .templateTail, .punctuator, .number,
        ])
    }

    @Test func rejectsUnterminatedCode() {
        for source in ["'open", "`open ${a}", "/* open", "a = /open"] {
            #expect(throws: YTMError.self) { try tokens(source) }
        }
    }
}

@Suite struct PlayerTrimmerTests {
    @Test func keepsOnlyWhatTheScramblerNeeds() throws {
        let script = try trimmed(testPlayer)
        #expect(script.contains("var helper"))
        #expect(script.contains("Url.prototype.unscramble"))
        #expect(script.contains("g.make"))
        #expect(!script.contains("var unused"), "unrelated code is dropped")
        #expect(!script.contains("g.other"), "unrelated namespace members are dropped")
        #expect(!script.contains("init()"), "top-level calls are dropped")
    }

    @Test func rejectsPlayersWithoutAScrambler() {
        let player = "var _yt_player={};(function(g){var window=this;g.a=function(){};})(_yt_player);"
        #expect(throws: YTMError.self) { try trimmed(player) }
        #expect(throws: YTMError.self) { try trimmed("not a player") }
    }

    /// A closer the tokeniser's guesses leave at the top level fails the
    /// trim rather than trapping on a statement that consumes nothing.
    @Test func rejectsAStrayCloserAtTheTopLevel() {
        for closer in [")", "]"] {
            let player = "var _yt_player={};(function(g){var window=this; \(closer) var a=1;})(_yt_player);"
            #expect(throws: YTMError.self) { try trimmed(player) }
        }
    }

    /// The player declares its names in one `var` list, naming a scrambler
    /// there must not keep everything else the list names.
    @Test func declaringANameIsNotUsingIt() throws {
        let player = """
            var _yt_player={};(function(g){var window=this;var ko,big,small;
            big=function(){return "big"};
            small=function(x){return x};
            ko=function(a){a.mark("alr","yes");return small(a)};
            })(_yt_player);
            """
        let script = try trimmed(player)
        #expect(script.contains("small=function"))
        #expect(!script.contains("big=function"))
    }

    /// YouTube's longest list has thousands of names, so following one mustn't queue the rest again each time
    @Test(.timeLimit(.minutes(1))) func followsALongListOnce() throws {
        let names = (0..<50_000).map { "a\($0)=\($0)" }.joined(separator: ",")
        let script = try trimmed(#"var p={};(function(g){var window=this;var "# + names + #",make=function(a){a.mark("alr","yes");return a7};})(p);"#)
        #expect(script.contains("var a0=0;") && script.contains("var a49999=49999;"))
    }

    /// `\u{FFFD}` is longer than the byte it stands for
    @Test func readsANameOfBrokenText() throws {
        let player = Array(testPlayer.replacing("var helper", with: "var ~,helper").utf8).map { $0 == UInt8(ascii: "~") ? 0xFF : $0 }
        _ = try? PlayerTrimmer(player)
    }

    /// A list is kept in full, as its other names may do something the scrambler needs, without what those use later.
    @Test func keepsAListInFull() throws {
        let player = """
            var _yt_player={};(function(g){var window=this;
            const {odd}=big,small=function(x){return odd||x},other=1;
            var make=function(a){a.mark("alr","yes");return small(a)},big;big.unused=1;
            var apart=2;
            })(_yt_player);
            """
        let script = try trimmed(player)
        #expect(script.contains("""
            const {odd}=big;
            const small=function(x){return odd||x};
            const other=1;
            var make=function(a){a.mark("alr","yes");return small(a)};
            var big;
            big.unused=1;
            _result.n
            """))
        #expect(script.contains("(make)("))
    }

    @Test func onlyAStatementOfTheBodyItselfMarksTheScrambler() throws {
        func player(_ body: String) -> String {
            "var _yt_player={};(function(g){var window=this;g.make=function(a){\(body)};})(_yt_player);"
        }
        for body in [#"a.mark("alr","yes")"#, #"if(a){b()}a.mark("alr","yes");c()"#, #"b();a.mark('alr','yes');"#] {
            #expect(try trimmed(player(body)).contains("(g.make)("))
        }
        for body in [#"if(a){a.mark("alr","yes")}"#, #"b=a.mark("alr","yes")"#, #"a.mark("alr","yes").c()"#, #"this.mark("alr","yes")"#] {
            #expect(throws: YTMError.self) { try trimmed(player(body)) }
        }
    }

    /// Statements JavaScript ends at a line break are split there, and get
    /// their semicolon back when kept.
    @Test func splitsStatementsAtLineBreaks() throws {
        let player = """
            var _yt_player={};(function(g){var window=this
            var used=function(x){return x}
            function skipped(){}
            g.make=function(a){a.mark("alr","yes");return used(a)}
            used.extra=1
            })(_yt_player);
            """
        let script = try trimmed(player)
        #expect(script.contains("var used=function(x){return x};\n"))
        #expect(script.contains("used.extra=1;\n"))
        #expect(!script.contains("skipped"))
    }
}

@Suite struct PlayerScriptTests {
    @Test func findsPlayerVersionAndTimestamp() {
        #expect(PlayerScript.playerId(inIframeAPI: #"...trustedScriptURL("https:\/\/www.youtube.com\/s\/player\/67288f35\/www-widgetapi.vflset")"#) == "67288f35")
        #expect(PlayerScript.playerId(inIframeAPI: "nothing here") == nil)
        #expect(PlayerScript.signatureTimestamp(in: Data("x={signatureTimestamp:20744,y:1}".utf8)) == 20744)
        #expect(PlayerScript.signatureTimestamp(in: Data("a={sts:19876}".utf8)) == 19876)
    }

    @Test func checksThePlayerHourlyOrSoonerAfterAFailure() {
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
        #expect(PlayerScripts.recheck == .seconds(24 * 60 * 60))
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
        let store = FileStore(directory: .temporaryDirectory.appending(path: "ytm-ttl-\(UUID().uuidString)"))
        let saved = PlayerScript(id: "0000abcd", signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-3600), iframeEtag: "\"e1\"")
        store.save(saved, to: .player)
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
        let staleStore = FileStore(directory: .temporaryDirectory.appending(path: "ytm-stale-\(UUID().uuidString)"))
        let stale = PlayerScript(id: "0000old1", signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-25 * 3600))
        staleStore.save(stale, to: .player)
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
            PlayerScript.markUnreadable(String(format: "%08x", index), in: store)
        }
        // Flush queued writes before simulating a fresh launch with a new FileStore
        #expect(store.exists(.playerUnreadable))
        let relaunched = FileStore(directory: directory)
        #expect(!PlayerScript.isUnreadable("00000000", in: relaunched), "oldest entries evicted past cap 16")
        #expect(!PlayerScript.isUnreadable("00000003", in: relaunched))
        #expect(PlayerScript.isUnreadable("00000004", in: relaunched), "most recent 16 entries persisted")
        #expect(PlayerScript.isUnreadable("00000013", in: relaunched))
    }

    @Test func unreadablePlayersHoldOnlyForTheBuildThatFoundThem() throws {
        let directory = URL.temporaryDirectory.appending(path: "ytm-unreadable-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory, build: "1.0")
        PlayerScript.markUnreadable("0000abcd", in: store)
        #expect(store.exists(.playerUnreadable))
        #expect(PlayerScript.isUnreadable("0000abcd", in: FileStore(directory: directory, build: "1.0")))
        #expect(!PlayerScript.isUnreadable("0000abcd", in: FileStore(directory: directory, build: "1.1")), "an update's trimmer may read it")

        try JSONEncoder().encode(["0000abcd"]).write(to: directory.appending(path: "player-unreadable.json"))
        #expect(!PlayerScript.isUnreadable("0000abcd", in: FileStore(directory: directory, build: "1.0")), "an unstamped older list is dropped")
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
        let dir = URL.temporaryDirectory.appending(path: "ytm-ldm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(PlayerScript(id: "0000abcd", signatureTimestamp: 20_000, code: "", checkedAt: .now), to: .player)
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
        let staleDir = URL.temporaryDirectory.appending(path: "ytm-ldm-stale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staleDir) }
        let staleStore = FileStore(directory: staleDir)
        staleStore.save(
            PlayerScript(id: "0000old1", signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-25 * 3600)),
            to: .player
        )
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
        let dir = URL.temporaryDirectory.appending(path: "ytm-fresh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(
            PlayerScript(id: "0000abcd", signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-60)),
            to: .player
        )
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
        let failingDir = URL.temporaryDirectory.appending(path: "ytm-fresh-fail-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: failingDir) }
        let failingStore = FileStore(directory: failingDir)
        failingStore.save(
            PlayerScript(id: "0000old1", signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-60)),
            to: .player
        )
        let failingScripts = PlayerScripts { _, _, _ in throw YTMError(.network, "offline") }
        #expect(try await failingScripts.player(store: failingStore).id == "0000old1")
        await failingScripts.suspect()
        let fallback = try await failingScripts.player(store: failingStore, awaitFresh: true)
        #expect(fallback.id == "0000old1", "keeps the held script when refresh fails")
    }

    @Test func speculativeConstrainedFailurePreservesOverdueRecheckForPlayback() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-recheck-ldm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(
            PlayerScript(id: "0000old1", signatureTimestamp: 20_000, code: "", checkedAt: .now.addingTimeInterval(-25 * 3600)),
            to: .player
        )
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
            #expect(!PlayerScript.isUnreadable("1234abcd", in: store))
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
            #expect(PlayerScript.isUnreadable("1234abcd", in: store))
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
            #expect(!PlayerScript.isUnreadable("1234abcd", in: store))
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

/// Serialised so spin-loop and memory-ceiling tests never starve or trip sibling solver timings
@Suite(.serialized) struct SolverTests {
    /// Counts calls in one context so tests can tell reuse from a fresh run
    private static let countingScript = #"""
        var calls = 0;
        _result.n = function(x) {
            calls += 1;
            if (x === "throw") throw new Error("boom");
            if (x === "bad") return 42;
            if (x === "hang") { while (true) {} }
            if (x === "slow") { var end = Date.now() + 400; while (Date.now() < end) {} }
            return calls + ":" + x;
        };
        _result.sig = function(x) { return calls + ":" + x; };
        """#

    @Test func solvesWithATrimmedPlayer() async throws {
        for script in [try trimmed(testPlayer), try await lean(testPlayer)] {
            #expect(try await Solver.solve(script, n: "abc", signature: "x/y") == Solver.Solution(n: "cba", signature: "y/x"))
        }
    }

    private func used(_ player: String) async throws -> String {
        let probe = try PlayerTrimmer(Array(player.utf8)).probe(n: "abc", signature: "xyz")
        return try #require(await Solver.solve(probe, n: "", signature: nil).n)
    }

    private func lean(_ player: String) async throws -> String {
        try await #require(PlayerTrimmer(Array(player.utf8)).lean(using: used(player)))
    }

    /// Only some inputs reach `rare`, one of them through a `catch` that would hide its absence
    @Test func leanScriptsAnswerInFullForAnInputThatNeedsMore() async throws {
        let player = testPlayer.replacing("var helper = function(x) { return", with: #"""
            var rare = function(x) { return x + "!"; };
            g.rarer = function(x) { return x + "?"; };
            var helper = function(x) {
                if (x === "rare") return rare(x);
                if (x === "caught") try { return g.rarer(x); } catch (e) { return "hidden"; }
                return
            """#)
        #expect(try await Set(used(player).split(separator: " ")) == [".make", "Url", "helper", "marker"])
        let script = try await lean(player)
        for (input, answer) in [("abc", "cba"), ("caught", "caught?"), ("abc", "cba")] {
            #expect(try await Solver.solve(script, n: input, signature: nil).n == answer)
        }
        Solver.evict()
        #expect(try await Solver.solve(script, n: "rare", signature: "caught") == Solver.Solution(n: "rare!", signature: "caught?"))
    }

    /// Each needs a list's other names, or a property found by a computed key, which a lean script can't know of
    @Test(arguments: [
        ("var count=0,bump=function(){return ++count},one=bump(),two=bump(),add=function(x){return x+two};", "cba2"),
        ("var table={},pad=(table.k='+',0),add=function(x){return x+table.k};", "cba+"),
        ("var from={m:'-'};const {m:sep}=from,add=function(x){return x+sep};", "cba-"),
    ])
    func wholeScriptsKeepWhatAListDoes(_ list: String, _ answer: String) async throws {
        let player = testPlayer
            .replacing("var helper", with: list + "var helper")
            .replacing("return x.split(\"\").reverse().join(\"\")", with: "return add(x.split(\"\").reverse().join(\"\"))")
        #expect(try await Solver.solve(trimmed(player), n: "abc", signature: nil).n == answer)
    }

    @Test func leanScriptsNoticeAPropertyFoundByAComputedKey() async throws {
        let player = testPlayer.replacing("var helper = function(x) {", with: #"""
            g.a1 = function(x) { return x + "!"; };
            var all = function() { return g.a1; };
            var helper = function(x) { if (x === "never") return all();
                var found = g["a" + x.length]; if (x === "r" && found) return found(x);
            """#)
        #expect(try await !used(player).split(separator: " ").contains(".a1"))
        let script = try await lean(player)
        #expect(try await Solver.solve(script, n: "r", signature: nil).n == "r!")
    }

    /// `extra` alone fills in `table`, which only one input shows
    @Test func leanScriptsAnswerInFullAfterAnyError() async throws {
        let player = testPlayer.replacing("var helper = function(x) {", with: #"""
            var table = {}, extra = (table.rare = function(x) { return x + "!"; }, 0);
            var helper = function(x) { if (table && x === "rare") return table.rare(x);
            """#)
        let script = try await lean(player)
        #expect(try await Solver.solve(script, n: "rare", signature: nil).n == "rare!")
        #expect(try await Solver.solve(script, n: "abc", signature: nil).n == "cba")
    }

    @Test func leavesNothingOutOfAListThatDestructures() async throws {
        let player = testPlayer.replacing("var helper", with: "var from = {m: 1}; const {m: hidden} = from, one = 1; var helper")
            .replacing("return x.split", with: "one; return x.split")
        #expect(try await PlayerTrimmer(Array(player.utf8)).lean(using: used(player)) == nil)
    }

    /// Every kind of definition the probe has to load by name, written so that a wrong value shows
    @Test func leanScriptsKeepEveryKindOfDefinition() async throws {
        let player = #"""
            var _yt_player={};(function(g){var window=this;
            const tag="\"\\'",odd=1;let bare,late=function(){return bare};
            class Base{end(x){return x+tag}}
            function flip(x){return x.split("").reverse().join("")}
            g.state={};g.state.used=1;bare="-";
            var Url=function(){this.p={}};Url.prototype.set=function(k,v){this.p[k]=v};
            Url.prototype.get=function(k){return this.p[k]};
            Url.prototype.run=function(){if(this.p.n)this.p.n=new Base().end(flip(this.p.n)+late()+g.state.used+typeof missing)};
            g.make=function(a){a=new Url;a.mark=function(){};a.mark("alr","yes");return a};
            })(_yt_player);
            """#
        #expect(try await Set(used(player).split(separator: " ")) == ["tag", "bare", "late", "Base", "flip", ".state", "Url", ".make"])
        for script in [try trimmed(player), try await lean(player)] {
            #expect(try await Solver.solve(script, n: "abc", signature: nil).n == #"cba-1undefined"\'"#)
        }
    }

    @Test func reusesTheWarmedContextAndReplacesItForANewScript() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60))
        let first = try await runner.solve(Self.countingScript, n: "a", signature: "x")
        let second = try await runner.solve(Self.countingScript, n: "b", signature: "y")
        #expect(first == Solver.Solution(n: "1:a", signature: "1:x"))
        #expect(second == Solver.Solution(n: "2:b", signature: "2:y"), "same script reuses the warmed context")

        let replaced = try await runner.solve(Self.countingScript + "\n// v2", n: "c", signature: nil)
        #expect(replaced == Solver.Solution(n: "1:c", signature: nil), "a new script starts a fresh context")

        // Queued on the runner's serial queue ahead of the next solve
        runner.drop()
        let afterEvict = try await runner.solve(Self.countingScript + "\n// v2", n: "d", signature: nil)
        #expect(afterEvict == Solver.Solution(n: "1:d", signature: nil), "eviction drops the cached context")
    }

    @Test func discardsTheContextAfterAnErrorOrTimeout() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .milliseconds(200))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))
        #expect(try await runner.solve(Self.countingScript, n: "b", signature: nil) == Solver.Solution(n: "2:b", signature: nil))

        await #expect(throws: YTMError.self) { try await runner.solve(Self.countingScript, n: "throw", signature: nil) }
        #expect(
            try await runner.solve(Self.countingScript, n: "c", signature: nil) == Solver.Solution(n: "1:c", signature: nil),
            "an exception discards the context"
        )

        await #expect(throws: YTMError.self) { try await runner.solve(Self.countingScript, n: "bad", signature: nil) }
        #expect(
            try await runner.solve(Self.countingScript, n: "d", signature: nil) == Solver.Solution(n: "1:d", signature: nil),
            "a bad answer discards the context"
        )

        let started = ContinuousClock.now
        await #expect(throws: YTMError.self) { try await runner.solve(Self.countingScript, n: "hang", signature: nil) }
        #expect(ContinuousClock.now - started < .seconds(2), "re-armed watchdog stops a runaway warm solve")
        #expect(
            try await runner.solve(Self.countingScript, n: "e", signature: nil) == Solver.Solution(n: "1:e", signature: nil),
            "a timed-out context is never reused"
        )
    }

    @Test func evictsTheWarmedContextAfterGoingIdle() async throws {
        let runner = Solver.Runner(idleTimeout: .milliseconds(80))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))
        #expect(try await runner.solve(Self.countingScript, n: "b", signature: nil) == Solver.Solution(n: "2:b", signature: nil))
        // Well past the timeout, so its eviction is queued ahead of the next solve
        try await Task.sleep(for: .milliseconds(250))
        #expect(
            try await runner.solve(Self.countingScript, n: "c", signature: nil) == Solver.Solution(n: "1:c", signature: nil),
            "idle timeout drops the context"
        )
    }

    @Test func loadsAScriptAheadOfItsFirstSolve() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(Int64.max))
        let loads = #"if (globalThis.loaded) throw "loaded twice"; globalThis.loaded = true; "# + Self.countingScript
        #expect(try await runner.solve(loads, n: nil, signature: nil) == Solver.Solution(n: nil, signature: nil))
        #expect(try await runner.solve(loads, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))
        #expect(try await runner.solve(loads, n: nil, signature: nil) == Solver.Solution(n: nil, signature: nil))
        #expect(
            try await runner.solve(loads, n: "b", signature: nil) == Solver.Solution(n: "2:b", signature: nil),
            "loading it again keeps the warmed context"
        )
        await #expect(throws: YTMError.self, "it really runs") { try await runner.solve("throw 1", n: nil, signature: nil) }
    }

    @Test func cancelsAQueuedSolveWithoutRunningOrEvicting() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .seconds(5))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))

        let slow = Task { try await runner.solve(Self.countingScript, n: "slow", signature: nil) }
        try await Task.sleep(for: .milliseconds(40))
        let queued = Task { try await runner.solve(Self.countingScript, n: "b", signature: nil) }
        try await Task.sleep(for: .milliseconds(40))
        queued.cancel()

        #expect(try await slow.value == Solver.Solution(n: "2:slow", signature: nil))
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(
            try await runner.solve(Self.countingScript, n: "c", signature: nil) == Solver.Solution(n: "3:c", signature: nil),
            "cancelled queued solve neither ran nor evicted the warmed context"
        )
    }

    @Test func cancelsAnInFlightSolveAtTheNextWatchdogTick() async throws {
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .seconds(5))
        #expect(try await runner.solve(Self.countingScript, n: "a", signature: nil) == Solver.Solution(n: "1:a", signature: nil))

        let started = ContinuousClock.now
        let hanging = Task { try await runner.solve(Self.countingScript, n: "hang", signature: nil) }
        try await Task.sleep(for: .milliseconds(50))
        hanging.cancel()

        await #expect(throws: CancellationError.self) { try await hanging.value }
        #expect(ContinuousClock.now - started < .seconds(2), "aborts at the next watchdog tick instead of waiting out the limit")
        #expect(
            try await runner.solve(Self.countingScript, n: "b", signature: nil) == Solver.Solution(n: "1:b", signature: nil),
            "a terminated context is evicted"
        )
    }

    @Test func stopsAPlayerThatNeverFinishes() async {
        let started = ContinuousClock.now
        await #expect(throws: YTMError.self) { try await Solver.solve("while (true) {}", n: "abc", signature: nil) }
        #expect(ContinuousClock.now - started < Solver.timeLimit * 2, "stopped at the time limit")
        await #expect(throws: YTMError.self, "stopped at the memory limit") {
            try await Solver.solve("var a = []; while (true) a.push(new Array(1e5).fill(1));", n: "abc", signature: nil)
        }
    }
}

@Suite struct PremiumResolverTests {
    private func format(_ itag: Int, _ mime: String, _ bitrate: Int, url: String? = "https://a", cipher: String? = nil) throws -> Format {
        var json: [String: Any] = ["itag": itag, "mimeType": mime, "bitrate": bitrate]
        json["url"] = url
        json["signatureCipher"] = cipher
        return try #require(Format(json: JSON(json)))
    }

    @Test func choosesPremiumFormatsFirst() throws {
        let opus = #"audio/webm; codecs="opus""#
        let free = try format(251, opus, 140_000)
        let premiumOpus = try format(774, opus, 260_000)
        let premiumAAC = try format(141, #"audio/mp4; codecs="mp4a.40.2""#, 260_000)
        func itag(_ choice: PremiumResolver.Choice) -> Int? {
            if case .play(let format) = choice { format.itag } else { nil }
        }
        let all = [free, premiumAAC, premiumOpus], no774 = [free, premiumAAC], onlyFree = [free]

        #expect(itag(PremiumResolver.choose(all, signedIn: true, anyFormat: false, maxKbps: nil)) == 774)
        #expect(itag(PremiumResolver.choose(no774, signedIn: true, anyFormat: false, maxKbps: nil)) == 141, "Premium AAC over free Opus")
        #expect(PremiumResolver.choose(onlyFree, signedIn: true, anyFormat: false, maxKbps: nil) == .notPremium)
        #expect(itag(PremiumResolver.choose(onlyFree, signedIn: true, anyFormat: true, maxKbps: nil)) == 251,
                "a known Premium account plays the free one from the same answer")
        #expect(itag(PremiumResolver.choose(all, signedIn: true, anyFormat: true, maxKbps: 192)) == 251, "a cap goes to the free formats")
        #expect(itag(PremiumResolver.choose(onlyFree, signedIn: false, anyFormat: false, maxKbps: nil)) == 251, "signed out takes what there is")
        #expect(PremiumResolver.choose([], signedIn: false, anyFormat: true, maxKbps: nil) == .noAudio)
    }

    @Test func skipsAPremiumDubForTheFreeOriginal() throws {
        func track(_ itag: Int, isDefault: Bool, _ xtags: String) throws -> Format {
            try #require(Format(json: JSON([
                "itag": itag, "url": "https://a", "mimeType": #"audio/webm; codecs="opus""#, "bitrate": 140_000,
                "audioTrack": ["audioIsDefault": isDefault], "xtags": xtags,
            ] as [String: Any])))
        }
        let formats = try [track(774, isDefault: true, "acont=dubbed-auto"), track(251, isDefault: true, "acont=dubbed-auto"),
                           track(251, isDefault: false, "acont=original")]
        #expect(PremiumResolver.choose(formats, signedIn: true, anyFormat: false, maxKbps: nil) == .notPremium, "no Premium original")
        guard case .play(let chosen) = PremiumResolver.choose(formats, signedIn: true, anyFormat: true, maxKbps: nil) else {
            Issue.record("nothing chosen")
            return
        }
        #expect(chosen.xtags == "acont=original")
    }

    @Test func unscramblesCipheredAndPlainURLs() async throws {
        let player = try PlayerScript(id: "test", signatureTimestamp: 1, code: trimmed(testPlayer))
        let opus = #"audio/webm; codecs="opus""#
        let ciphered = try format(774, opus, 260_000, url: nil, cipher: "s=x%2Fy%2B&sp=sig&url=https%3A%2F%2Fr1---sn-a.googlevideo.com%2Fvideoplayback%3Fitag%3D774%26n%3Dabc%26lmt%3D1")
        let url = try await PremiumResolver.unscramble(ciphered, with: player)
        #expect(url.host() == "r1---sn-a.googlevideo.com")
        #expect(url.query() == "itag=774&n=cba&lmt=1&sig=%2By%2Fx")

        let plain = try format(251, opus, 140_000, url: "https://r2---sn-b.googlevideo.com/videoplayback?n=xyz&itag=251")
        #expect(try await PremiumResolver.unscramble(plain, with: player).query() == "n=zyx&itag=251")

        let elsewhere = try format(251, opus, 140_000, url: "https://example.com/videoplayback?n=xyz")
        await #expect(throws: YTMError.self) { try await PremiumResolver.unscramble(elsewhere, with: player) }
    }

    @Test func decodesFormFields() {
        #expect(PremiumResolver.formFields("s=a%3Db+c&sp=sig&flag") == ["s": "a=b c", "sp": "sig", "flag": ""])
    }
}

private final class OfflinePremiumProtocol: URLProtocol {
    static let attempts = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.attempts.withLock { $0 += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
    }
}

@Suite(.serialized) struct PremiumResolverNetworkTests: StubbedSuite {
    static let stub = StubLog()
    private let session = StubServer<PremiumResolverNetworkTests>.session

    private func signedInAuth() async throws -> GoogleAuth {
        let auth = GoogleAuth(persists: false)
        let cookie = try #require(HTTPCookie(properties: [
            .name: "SAPISID", .value: "premiumtest", .domain: ".youtube.com", .path: "/",
        ]))
        try await auth.signIn(cookies: [cookie])
        return auth
    }

    private func premiumPayload() -> Data {
        Data(#"""
            {"playabilityStatus":{"status":"OK"},
             "streamingData":{"adaptiveFormats":[
               {"itag":774,"url":"https://r1.googlevideo.com/videoplayback?itag=774","mimeType":"audio/webm; codecs=\"opus\"","bitrate":260000}
             ]},
             "playbackTracking":{"videostatsPlaybackUrl":{"baseUrl":"https://s.youtube.com/api/stats/playback?ns=yt"}}}
            """#.utf8)
    }

    @Test func wantTrackingFalseOmitsTrackingMaskAndSkipsPlayTrackings() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-prem-track-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let auth = try await signedInAuth()
        let login = await PlayReport.login(auth)
        let tube = InnerTube(auth: auth, store: FileStore(directory: dir), session: session)
        let player = try PlayerScript(id: "test", signatureTimestamp: 1, code: trimmed(testPlayer))
        let resolver = PremiumResolver(innerTube: tube, player: player)

        Self.stub.reset([
            .init(status: 200, headers: [:], body: premiumPayload()),
            .init(status: 200, headers: [:], body: premiumPayload()),
        ])
        let noTrackID = "notrack-\(UUID().uuidString)"
        let trackID = "tracked-\(UUID().uuidString)"
        _ = try await resolver.resolve(videoId: noTrackID, signedIn: true, anyFormat: false, maxKbps: nil, wantTracking: false)
        _ = try await resolver.resolve(videoId: trackID, signedIn: true, anyFormat: false, maxKbps: nil, wantTracking: true)

        let masks = Self.stub.seenRequests.withLock { $0.map { $0.value(forHTTPHeaderField: "X-Goog-FieldMask") } }
        #expect(masks == [
            InnerTube.addingVisitorData(to: PlayerResponse.premiumFormatMask),
            InnerTube.addingVisitorData(to: PlayerResponse.premiumFieldMask),
        ])
        let untracked = PlayTrackings.shared.withLock { $0.take(videoId: noTrackID, login: login, at: .now) }
        let tracked = PlayTrackings.shared.withLock { $0.take(videoId: trackID, login: login, at: .now) }
        #expect(untracked == nil)
        #expect(tracked != nil)
        await auth.signOut()
    }

    @Test func networkErrorOnFirstWebClientSkipsWebCreator() async throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-prem-offline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let auth = try await signedInAuth()
        OfflinePremiumProtocol.attempts.withLock { $0 = 0 }
        let offlineSession = ephemeralStubSession(for: OfflinePremiumProtocol.self)
        defer { offlineSession.invalidateAndCancel() }
        let tube = InnerTube(auth: auth, store: FileStore(directory: dir), session: offlineSession)
        let player = try PlayerScript(id: "test", signatureTimestamp: 1, code: trimmed(testPlayer))
        let resolver = PremiumResolver(innerTube: tube, player: player)

        do {
            _ = try await resolver.resolve(videoId: "vid1", signedIn: true, anyFormat: false, maxKbps: nil)
            Issue.record("expected network error")
        } catch let error as YTMError {
            #expect(error.kind == .network)
        }
        let attemptCount = OfflinePremiumProtocol.attempts.withLock(\.self)
        #expect(attemptCount == 1, "does not retry webCreator on dead network")
        await auth.signOut()
    }
}
