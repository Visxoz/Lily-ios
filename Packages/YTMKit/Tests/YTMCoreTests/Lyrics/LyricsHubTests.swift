import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite struct LyricsHubTests {
    private func event(_ provider: String, _ results: [String: String]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["provider": provider, "results": results])
        return "event: provider\ndata: \(String(decoding: data, as: UTF8.self))\n\n"
    }

    /// The whole answer, as one that has already ended.
    private func read(_ text: String) async -> LyricsHub.Found {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        continuation.yield(Data(text.utf8))
        continuation.finish()
        return await LyricsHub.found(streamingChunks: stream)
    }

    private func token(claims: String) -> String {
        let payload = Data(claims.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "header.\(payload).signature"
    }

    @Test func readsEachSitesLyricsBestFirst() async throws {
        let ttml = #"<tt xmlns="http://www.w3.org/ns/ttml"><body><div><p begin="1.0" end="2.0">Alpha</p></div></body></tt>"#
        let qrc = #"<QrcInfos><Lyric_1 LyricContent="[1000,1000]Alpha(1000,1000)"/></QrcInfos>"#
        let stream = try [
            "event: metadata\r\ndata: {\"song\":\"Dummy Song\"}\r\n\r\n",
            event("lrclib", ["synced": "[00:01.00]Alpha", "plain": "Alpha"]),
            event("qq", ["lyrics": String(decoding: try JSONSerialization.data(withJSONObject: ["lyrics": qrc]), as: UTF8.self)]),
            event("binimum", ["lyrics": ttml, "timingType": "line"]),
            event("golyrics", ["lyrics": String(decoding: try JSONSerialization.data(withJSONObject: ["ttml": ttml]), as: UTF8.self)]),
            event("kugou", ["lyrics": #"{"lyrics":"[00:01.00]Alpha"}"#]),
            event("someday", ["lyrics": "Alpha"]),
            "data: [DONE]\n\n",
        ].joined()
        let found = await read(stream)
        #expect(found.apple.map(\.source) == ["Source: Better Lyrics", "Source: lrc.red"])
        #expect(found.others.map(\.source) == ["Source: QQ Music", "Source: KuGou", "Source: LRCLIB"])
        #expect(found.others.first?.isWordSynced == true)
        #expect((found.apple + found.others).allSatisfy { $0.lines == ["Alpha"] && $0.starts == [1] })
        #expect(found.answered == ["lrclib", "qq", "binimum", "golyrics", "kugou", "someday"])
        #expect(await read("<html>busy</html>") == LyricsHub.Found())
    }

    @Test func readsWhenAPassWasIssuedAndLapses() throws {
        let pass = try #require(HubPass.Saved(jwt: token(claims: #"{"iat":1795411254,"exp":1795497654,"ip":"192.0.2.1"}"#)))
        #expect(pass.issued == Date(timeIntervalSince1970: 1_795_411_254))
        #expect(pass.expiry.timeIntervalSince(pass.issued) == 86_400)
        #expect(HubPass.Saved(jwt: "not a token") == nil)
        #expect(HubPass.Saved(jwt: "a.e30.c") == nil, "no times")
        #expect(!HubPass.renewsEarly(pass, now: pass.expiry - 8_700), "over a tenth left")
        #expect(HubPass.renewsEarly(pass, now: pass.expiry - 8_600), "under a tenth left")
        let month = HubPass.Saved(jwt: "a", issued: pass.issued, expiry: pass.issued + 30 * 24 * 60 * 60)
        #expect(!HubPass.renewsEarly(month, now: month.expiry - 3_601, within: .seconds(3_600)), "a long pass is used for its life")
        #expect(HubPass.renewsEarly(month, now: month.expiry - 3_599, within: .seconds(3_600)))
        let none = HubPass.Saved(jwt: "", issued: pass.issued, expiry: pass.issued + 40 * 60)
        #expect(!HubPass.renewsEarly(none, now: none.expiry - 241, within: .seconds(3_600)), "a short one still in its last tenth")
        #expect(HubPass.renewsEarly(none, now: none.expiry - 239, within: .seconds(3_600)))
        let half = HubPass.Saved(jwt: "a", issued: pass.issued, expiry: pass.issued + 30 * 60)
        #expect(!HubPass.renewsEarly(half, now: half.issued + 60, within: .seconds(3_600)), "a short one isn't renewed for its whole life")
    }

    @Test func aSongAskingWhileAPassIsOnItsWayIsNotFinal() async {
        let hub = HubPass(persists: false)
        let (gate, open) = AsyncStream<Never>.makeStream()
        hub.use {
            for await _ in gate {}
            return .failed(.noBox)
        }
        let start = ContinuousClock.now
        #expect(!hub.missed(since: start))
        #expect(await hub.pass(within: .milliseconds(50)) == nil, "waits no longer than asked")
        #expect(hub.missed(since: start), "still on its way")
        open.finish()
        #expect(await hub.pass(within: .seconds(5)) == nil, "the check failed")
        #expect(hub.missed(since: start), "ended after the fetch began")
        #expect(!hub.missed(since: .now), "fetches after it stand")
    }

    @Test(.timeLimit(.minutes(1))) func aCancelledPickerDoesNotStartACheckOrMarkOtherSongsAsMissed() async {
        let hub = HubPass(persists: false)
        let gate = CallGate()
        hub.use {
            await gate.enter()
            return .failed(.noBox)
        }
        let start = ContinuousClock.now
        let dismissed = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await hub.pass(within: .seconds(30))
        }
        #expect(await dismissed.value == nil)
        #expect(await gate.runs == 0)

        let waiting = Task { await hub.pass(within: .seconds(30)) }
        await gate.waitUntilEntered()
        waiting.cancel()
        #expect(await waiting.value == nil)
        #expect(!hub.missed(since: start))
        await gate.open()
        #expect(await hub.pass(within: .seconds(5)) == nil)
        #expect(await gate.runs == 1)
    }

    @Test func aSlowOrFailingSiteIsNone() async {
        #expect(await LyricsSite.within(.seconds(5)) { 1 } == 1)
        #expect(await LyricsSite.within(.seconds(5)) { () throws -> Int? in throw CancellationError() } == nil)
        let clock = ContinuousClock()
        let started = clock.now
        #expect(await LyricsSite.within(.milliseconds(50)) { () async throws -> Int? in
            try await Task.sleep(for: .seconds(10))
            return 1
        } == nil)
        #expect(clock.now - started < .seconds(2), "the slow fetch is cancelled")
    }

    @Test(.timeLimit(.minutes(1))) func hungRenewalIsAbandonedAndLateCompletionDoesNotClobberFreshPass() async throws {
        let issued = Int(Date.now.timeIntervalSince1970)
        let freshPass = try #require(HubPass.Saved(jwt: token(claims: #"{"iat":\#(issued),"exp":\#(issued + 3600)}"#)))
        let attempts = Mutex(0)
        let firstCancelled = Mutex(false)
        let (firstStarted, markFirstStarted) = AsyncStream<Void>.makeStream()
        let (releaseFirst, openFirst) = AsyncStream<Void>.makeStream()
        let hub = HubPass(persists: false, renewalLimit: .milliseconds(30)) { token in
            token == "ok" ? freshPass : nil
        }
        hub.use {
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 1 {
                markFirstStarted.yield()
                for await _ in releaseFirst { break }
                if Task.isCancelled { firstCancelled.withLock { $0 = true } }
                // Finish late with `.failed` after being abandoned
                return .failed(.noBox)
            }
            return .passed(token: "ok")
        }

        #expect(await hub.pass(within: .milliseconds(10)) == nil)
        for await _ in firstStarted { break }
        try await Task.sleep(for: .milliseconds(45))

        // Past renewalLimit, a fresh caller abandons the hung renewal and gets the new pass
        let recovered = await hub.pass(within: .seconds(5))
        let attemptCount = attempts.withLock(\.self)
        #expect(recovered == freshPass.jwt)
        #expect(attemptCount == 2)

        // Letting the abandoned renewal finish late must not clear the saved pass or trigger backoff
        openFirst.finish()
        try await Task.sleep(for: .milliseconds(20))
        let wasCancelled = firstCancelled.withLock(\.self)
        #expect(wasCancelled)
        #expect(await hub.pass(within: .seconds(5)) == freshPass.jwt)
    }

    @Test(.timeLimit(.minutes(1))) func forgettingMidExchangeStoresNothingAndWakesWaiters() async throws {
        let issued = Int(Date.now.timeIntervalSince1970)
        let freshPass = try #require(HubPass.Saved(jwt: token(claims: #"{"iat":\#(issued),"exp":\#(issued + 3600)}"#)))
        let (exchanging, markExchanging) = AsyncStream<Void>.makeStream()
        let (release, open) = AsyncStream<Void>.makeStream()
        let hub = HubPass(persists: false) { _ in
            markExchanging.yield()
            for await _ in release { break }
            return freshPass
        }
        hub.use { .passed(token: "ok") }
        let start = ContinuousClock.now
        async let waiting = hub.pass(within: .seconds(20))
        for await _ in exchanging { break }
        await hub.forget()
        #expect(await waiting == nil)
        #expect(ContinuousClock.now - start < .seconds(10), "woken, not left to time out")
        open.finish()
        try await Task.sleep(for: .milliseconds(20))
        hub.use { .skipped }
        #expect(await hub.pass(within: .milliseconds(50)) == nil, "the late exchange stored nothing")
    }

    @Test(.timeLimit(.minutes(1))) func saysWhyThereIsNoPass() async throws {
        for (check, miss) in [(LyricsHub.Check.needsTap, HubPass.Miss.needsTap), (.failed(.timedOut), .failed(.timedOut)), (.passed(token: "t"), .refused)] {
            let hub = HubPass(persists: false) { _ in nil }
            hub.use { check }
            #expect(await hub.miss() == .checking)
            #expect(await hub.pass(within: .seconds(5)) == nil)
            #expect(await hub.miss() == miss)
        }
        let unreachable = HubPass(persists: false) { _ in throw URLError(.notConnectedToInternet) }
        unreachable.use { .passed(token: "t") }
        #expect(await unreachable.pass(within: .seconds(5)) == nil)
        #expect(await unreachable.miss() == .unreachable, "a server out of reach isn't a refusal")
        #expect(try await HubPass.reaching { throw YTMError(status: 403) } == nil)
        await #expect(throws: URLError.self) { try await HubPass.reaching { throw URLError(.timedOut) } }
    }

    @Test(.timeLimit(.minutes(1))) func declinedCheckWaitsForForget() async {
        let lyrics = HubPass(persists: false) { _ in nil }
        lyrics.use { .declined }
        #expect(await lyrics.pass(within: .seconds(5)) == nil)
        #expect(await lyrics.miss() == .needsTap, "only a declinable pass holds off")
        let hub = HubPass(persists: false, declinable: true) { _ in HubPass.Saved(jwt: "j", issued: .now, expiry: .now + 3600) }
        hub.use { .declined }
        #expect(await hub.pass(within: .seconds(5)) == nil)
        #expect(await hub.miss() == .declined)
        hub.use { .passed(token: "t") }
        #expect(await hub.pass(within: .seconds(5)) == nil, "no check runs once put off")
        await hub.forget()
        #expect(await hub.pass(within: .seconds(5)) == "j", "forgetting lets the next song check again")
    }

    @Test(.timeLimit(.minutes(1))) func refusedPassWaitsOutTheCheckGap() async {
        let hub = HubPass(persists: false, checkGap: .seconds(600)) { _ in HubPass.Saved(jwt: "j", issued: .now - 120, expiry: .now + 3600) }
        hub.use { .passed(token: "t") }
        #expect(await hub.pass(within: .seconds(5)) == "j")
        await hub.refused("j")
        #expect(await hub.pass(within: .seconds(5)) == nil, "a server refusing each pass can't run checks back to back")
        #expect(await hub.miss() == .refused)
    }

    @Test(.timeLimit(.minutes(1))) func skippedRenewalMarksInFlightLookupAsProvisional() async {
        let hub = HubPass(persists: false)
        hub.use { .skipped }
        let start = ContinuousClock.now
        #expect(await hub.pass(within: .seconds(5)) == nil)
        #expect(hub.missed(since: start), "lookup started before background skip stays provisional")
        #expect(!hub.missed(since: .now), "lookup starting after skip isn't marked by the earlier one")
    }

    @Test func hubCacheKeyIgnoresAlbumMetadata() {
        let first = Track(
            id: "v1", title: "Song", artists: [ArtistRef(id: nil, name: "Band")],
            album: AlbumRef(id: "a1", name: "Single"), duration: 200
        )
        let second = Track(
            id: "v1", title: "Song", artists: [ArtistRef(id: nil, name: "Band")],
            album: AlbumRef(id: "a2", name: "Greatest Hits"), duration: 200
        )
        #expect(LyricsHub.CacheKey(first) == LyricsHub.CacheKey(second))
    }
}
