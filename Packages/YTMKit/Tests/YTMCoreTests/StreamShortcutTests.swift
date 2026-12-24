import Foundation
import Synchronization
import Testing
@testable import YTMCore

/// The requests a play saves: tracking reused from the Premium answer, the saved player script at
/// launch, and free clients that fail kept from going first.
@Suite struct StreamShortcutTests {
    private let now = ContinuousClock.now

    // MARK: - Free clients

    @Test func clientsThatFailedGoAfterTheRest() {
        let names = { (cut: [String], failed: [String: ContinuousClock.Instant]) in
            StreamResolver.clients(cut: cut, failed: failed, at: now).map(\.name)
        }
        #expect(names([], [:]) == ["VISIONOS", "VISIONOS 0.1", "IOS_PRODUCER"])
        #expect(names([], ["VISIONOS": now]) == ["VISIONOS 0.1", "IOS_PRODUCER", "VISIONOS"])
        #expect(
            names([], ["VISIONOS": now, "IOS_PRODUCER": now - .seconds(60)]) == ["VISIONOS 0.1", "IOS_PRODUCER", "VISIONOS"],
            "failed longest ago first"
        )
        #expect(names([], ["VISIONOS": now - StreamResolver.demotedFor]) == ["VISIONOS", "VISIONOS 0.1", "IOS_PRODUCER"], "for a while only")
        #expect(names(["VISIONOS"], ["IOS_PRODUCER": now]) == ["VISIONOS 0.1", "IOS_PRODUCER", "VISIONOS"], "cut-off clients stay last")
    }

    @Test func aPassDemotesTheClientsBeforeTheOneThatPlayed() {
        // Any name will do, a dropped client's failure still ages out
        var failed = ["OLD": now - StreamResolver.demotedFor, "IOS_PRODUCER": now - .seconds(60)]
        StreamResolver.record(&failed, failing: ["VISIONOS"], played: "IOS_PRODUCER", at: now)
        #expect(failed == ["VISIONOS": now], "the one that played is not demoted, and old failures go")
    }

    // MARK: - Play tracking

    private func player(_ base: String = "https://s.youtube.com/api/stats/playback?ns=yt") throws -> JSON {
        try JSON(data: Data(#"{"streamingData":{},"playbackTracking":{"videostatsPlaybackUrl":{"baseUrl":"\#(base)"}}}"#.utf8))
    }

    private func base(_ player: JSON?) -> String? {
        player?["playbackTracking", "videostatsPlaybackUrl", "baseUrl"].string
    }

    @Test func trackingIsReusedWhileFreshForTheSameAccount() throws {
        var kept = PlayTrackings()
        kept.keep(try player(), videoId: "a", login: 1, at: now)
        let taken = kept.take(videoId: "a", login: 1, at: now + .seconds(5))
        #expect(base(taken) == "https://s.youtube.com/api/stats/playback?ns=yt")
        #expect(taken?["streamingData"].exists == false, "only the tracking is kept")
        #expect(base(kept.take(videoId: "a", login: 1, at: now + .seconds(30))) == "https://s.youtube.com/api/stats/playback?ns=yt", "replays reuse fresh tracking")
    }

    @Test func trackingIsRefusedForAnotherAccountOrOnceStale() throws {
        var kept = PlayTrackings()
        kept.keep(try player(), videoId: "a", login: 1, at: now)
        #expect(kept.take(videoId: "a", login: 2, at: now) == nil)
        kept.keep(try player(), videoId: "e", login: 1, at: now)
        #expect(kept.take(videoId: "e", login: nil, at: now) == nil)
        kept.keep(try player(), videoId: "b", login: 1, at: now)
        #expect(kept.take(videoId: "b", login: 1, at: now + PlayTrackings.freshFor) == nil)
        kept.keep(try player(), videoId: "c", login: nil, at: now)
        #expect(kept.take(videoId: "c", login: nil, at: now) == nil, "signed out keeps nothing")
        kept.keep(try JSON(data: Data(#"{"playbackTracking":{"videostatsWatchtimeUrl":{"baseUrl":"x"}}}"#.utf8)), videoId: "d", login: 1, at: now)
        #expect(kept.take(videoId: "d", login: 1, at: now) == nil, "no stats URL, so reportPlay asks itself")
        let signedOut = #"{"responseContext":{"serviceTrackingParams":[{"params":[{"key":"logged_in","value":"0"}]}]},"playbackTracking":{"videostatsPlaybackUrl":{"baseUrl":"x"}}}"#
        kept.keep(try JSON(data: Data(signedOut.utf8)), videoId: "f", login: 1, at: now)
        #expect(kept.take(videoId: "f", login: 1, at: now) == nil, "answered as signed out")
    }

    @Test func trackingKeepsOnlySoMany() throws {
        var kept = PlayTrackings()
        for n in 0...PlayTrackings.limit {
            kept.keep(try player(), videoId: "\(n)", login: 1, at: now + .milliseconds(n))
        }
        #expect(kept.take(videoId: "0", login: 1, at: now) == nil, "the oldest goes")
        #expect(kept.take(videoId: "\(PlayTrackings.limit)", login: 1, at: now) != nil)
    }

    @Test func coldReportPlayPopulatesPlayTrackingsForReplayAndSkipsOnAccountChange() async throws {
        final class TrackingBox: Sendable {
            let store = Mutex(PlayTrackings())
        }
        let dir = URL.temporaryDirectory.appending(path: "ytm-play-report-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: GoogleAuth(persists: false), store: FileStore(directory: dir), pages: PageStore(directory: dir.appending(path: "pages")))
        let response = try JSON(data: Data(#"""
            {"playbackTracking":{
              "videostatsPlaybackUrl":{"baseUrl":"https://s.youtube.com/api/stats/playback?ns=yt"},
              "videostatsWatchtimeUrl":{"baseUrl":"https://s.youtube.com/api/stats/watchtime?ns=yt"}}}
            """#.utf8))
        let box = TrackingBox()
        let take: (String, Int?) -> JSON? = { id, login in
            box.store.withLock { $0.take(videoId: id, login: login, at: .now) }
        }
        let keep: (JSON, String, Int?) -> Void = { player, id, login in
            box.store.withLock { $0.keep(player, videoId: id, login: login, at: .now) }
        }
        var fetches = 0
        var pings = 0
        let first = try await api.performPlayReport(
            videoId: "vid12345678",
            sessionCookie: { "SAPISID=acc1" },
            takeTracking: take,
            keepTracking: keep,
            fetchPlayer: { _, _ in
                fetches += 1
                return response
            },
            ping: { _, _ in pings += 1 }
        )
        let replay = try await api.performPlayReport(
            videoId: "vid12345678",
            sessionCookie: { "SAPISID=acc1" },
            takeTracking: take,
            keepTracking: keep,
            fetchPlayer: { _, _ in
                fetches += 1
                return response
            },
            ping: { _, _ in pings += 1 }
        )
        #expect(first != nil && replay != nil)
        #expect(fetches == 1, "cold reportPlay caches tracking so replay skips a second /player")
        #expect(pings == 2)

        // If the account switches while cold /player is in flight, tracking is not stored
        var activeCookie: String? = "SAPISID=acc1"
        _ = try await api.performPlayReport(
            videoId: "vidSwitched",
            sessionCookie: { activeCookie },
            takeTracking: take,
            keepTracking: keep,
            fetchPlayer: { _, _ in
                activeCookie = "SAPISID=acc2"
                return response
            },
            ping: { _, _ in }
        )
        #expect(box.store.withLock { $0.take(videoId: "vidSwitched", login: PlayReport.login("SAPISID=acc1"), at: .now) } == nil)
    }

    @Test func forgetSavedContentPagesClearsPlayTrackings() throws {
        let dir = URL.temporaryDirectory.appending(path: "ytm-forget-tracking-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = YTMusic(auth: GoogleAuth(persists: false), store: FileStore(directory: dir), pages: PageStore(directory: dir.appending(path: "pages")))
        let videoId = "forget-\(UUID().uuidString)"
        let tracking = try player()
        PlayTrackings.shared.withLock { $0.keep(tracking, videoId: videoId, login: 77, at: .now) }
        api.forgetSavedContentPages()
        #expect(PlayTrackings.shared.withLock { $0.take(videoId: videoId, login: 77, at: .now) } == nil)
    }

    // MARK: - Player script

    private func store() -> FileStore {
        FileStore(directory: .temporaryDirectory.appending(path: "ytm-player-\(UUID().uuidString)"))
    }

    @Test func launchPlaysTheSavedScriptWhileYouTubesIsChecked() async throws {
        let store = store()
        store.save(PlayerScript(id: "0000abcd", signatureTimestamp: 20000, code: ""), to: .player)
        let (asked, ask) = AsyncStream.makeStream(of: Void.self)
        let scripts = PlayerScripts { _, _, _ in
            ask.yield()
            throw YTMError(.parse, "offline")
        }
        #expect(try await scripts.player(store: store).id == "0000abcd")
        var checks = asked.makeAsyncIterator()
        _ = await checks.next()
        #expect(try await scripts.player(store: store).id == "0000abcd", "kept while the check runs or once it fails")
    }

    @Test func withoutASavedScriptLaunchWaitsForYouTubes() async throws {
        let scripts = PlayerScripts { _, _, _ in throw YTMError(.parse, "offline") }
        let store = store()
        await #expect(throws: YTMError.self) { try await scripts.player(store: store) }
        await #expect(throws: YTMError.playerUnprepared) { try await scripts.player(store: store) }
    }
}
