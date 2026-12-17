import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct WatchReportTests {
    private let start = ContinuousClock.now

    private func ping() throws -> WatchTime {
        WatchTime(url: try #require(URL(string: "https://s.youtube.com/api/stats/watchtime")), scheduled: [10, 20, 30], every: 40, login: nil)
    }

    private func at(_ seconds: Double) -> ContinuousClock.Instant {
        start + .milliseconds(Int(seconds * 1000))
    }

    @Test func joinsStretchesPlayedOnAndSplitsThemAtASeek() {
        var report = WatchReport(started: start)
        for (position, time) in [(0.0, 0.0), (0.25, 0.25), (0.5, 0.5), (60, 0.75), (60.25, 1)] {
            report.tick(position: position, speed: 1, at: at(time))
        }
        #expect(report.stretches == [0...0.5, 60...60.25])
    }

    @Test func aSeekWhilePausedIsNotHeard() {
        var report = WatchReport(started: start)
        report.tick(position: 0, speed: 1, at: at(0))
        report.tick(position: 0.25, speed: 1, at: at(0.25))
        report.seeked()
        report.tick(position: 30.25, speed: 1, at: at(60))
        report.tick(position: 30.5, speed: 1, at: at(60.25))
        #expect(report.stretches == [0...0.25, 30.25...30.5], "30 s sought to over a minute paused")
    }

    @Test func pingsOnTheScheduleOnPausingAndAsThePlayEnds() throws {
        var report = WatchReport(started: start)
        report.tick(position: 0, speed: 1, at: at(0))
        report.tick(position: 0.25, speed: 1, at: at(0.25))
        let unknown = report.flush(.now, paused: true, at: at(1))
        #expect(unknown == nil && report.stretches == [0...0.25], "kept until the play's report says where")

        report.answered(try ping())
        let early = report.flush(.due, paused: false, at: at(5))
        #expect(early == nil)
        let duePing = report.flush(.due, paused: false, at: at(10))
        let due = try #require(duePing)
        #expect(due.watched.stretches == [0...0.25] && due.watched.elapsed == .seconds(10) && !due.watched.last)
        let nothingNew = report.flush(.now, paused: true, at: at(12))
        #expect(nothingNew == nil, "nothing heard since")

        report.tick(position: 0.5, speed: 1, at: at(0.5))
        let pausedPing = report.flush(.now, paused: true, at: at(15))
        let paused = try #require(pausedPing)
        #expect(paused.watched.paused && paused.watched.stretches == [0.25...0.5])
        report.tick(position: 0.75, speed: 1, at: at(0.75))
        let skipped = report.flush(.due, paused: false, at: at(25))
        #expect(skipped == nil, "the pause used up the slot at 20 s")
        let lastPing = report.flush(.last, paused: false, at: at(26))
        let last = try #require(lastPing)
        #expect(last.watched.last)
    }

    @Test func pausingSendsTheWatchTime() async throws {
        let rig = Rig()
        let watch = try ping()
        rig.music.set {
            $0.signedIn = true
            $0.watchTime = watch
        }
        await rig.player.start()
        await rig.play(songs("a", "b"))
        rig.player.onTick()
        rig.audio.currentTime = 0.2
        rig.player.onTick()
        #expect(rig.player.recorder.hasWatchTime)
        rig.player.togglePlayPause()
        #expect(!rig.player.recorder.hasWatchTime)
        await rig.settle()
        let sent = try #require(rig.music.calls.first { $0.hasPrefix("watchtime") })
        #expect(sent.contains("st=0.000&et=0.200") && sent.contains("state=paused"))

        rig.player.next()
        await rig.settle()
        await rig.soundStarts()
        #expect(rig.music.calls.filter { $0.hasPrefix("watchtime") }.count == 1, "skips empty final=1 ping when pause already flushed")

        // Playing further without pausing still sends a final=1 ping with the new stretch
        rig.player.onTick()
        rig.audio.currentTime = 0.4
        rig.player.onTick()
        rig.player.stop()
        await rig.settle()
        let last = try #require(rig.music.calls.last { $0.hasPrefix("watchtime") })
        #expect(last.contains("final=1") && last.contains("st=0.000&et=0.400"))
    }

    @Test func anOldPlaysWatchTimeNeverGoesOutAfterTheAccountChanges() async throws {
        let rig = Rig()
        let watch = try ping()
        rig.music.set {
            $0.signedIn = true
            $0.watchTime = watch
        }
        await rig.player.start()
        await rig.play(songs("a"))
        rig.player.onTick()
        rig.audio.currentTime = 0.2
        rig.player.onTick()
        await rig.player.accountDidChange()
        rig.player.togglePlayPause()
        await rig.settle()
        #expect(!rig.music.calls.contains { $0.hasPrefix("watchtime") })
    }

    @Test func coalescedCadenceWidensDuePingsWhilePreservingPauseAndEndFlushes() throws {
        var report = WatchReport(started: start)
        report.answered(try ping())
        report.tick(position: 0, speed: 1, at: at(0))
        report.tick(position: 0.25, speed: 1, at: at(0.25))

        // Intermediate scheduled slots (10, 20, 30, 40, 80 s) stay silent while coalesced
        for second in [10.0, 20.0, 30.0, 40.0, 80.0, 119.0] {
            let skipped = report.flush(.due, paused: false, coalesced: true, at: at(second))
            #expect(skipped == nil)
        }
        let firstDue = report.flush(.due, paused: false, coalesced: true, at: at(120))
        let first = try #require(firstDue)
        #expect(first.watched.stretches == [0...0.25] && first.watched.elapsed == .seconds(120) && !first.watched.last)

        report.tick(position: 0.5, speed: 1, at: at(0.5))
        let skippedPaused = report.flush(.due, paused: false, coalesced: true, at: at(200))
        #expect(skippedPaused == nil)
        let pausedFlush = report.flush(.now, paused: true, coalesced: true, at: at(205))
        let paused = try #require(pausedFlush)
        #expect(paused.watched.paused && paused.watched.stretches == [0.25...0.5])

        report.tick(position: 0.75, speed: 1, at: at(0.75))
        let lastFlush = report.flush(.last, paused: false, coalesced: true, at: at(210))
        let last = try #require(lastFlush)
        #expect(last.watched.last && last.watched.stretches == [0.5...0.75])
    }

    @Test func offlinePlaybackNeverFiresReportPlayOrWatchTimePings() async throws {
        let rig = Rig()
        let watch = try ping()
        rig.music.set {
            $0.signedIn = true
            $0.watchTime = watch
        }
        _ = await started(rig)
        rig.player.downloads.index.songs["a"] = DownloadedSong(track: song("a"), stream: FakeMusic.stream("a"), added: .now)
        rig.player.downloads.follow(online: false, metered: false)
        await rig.yieldToTasks()

        // Playing a downloaded song while offline skips reportPlay and watchtime pings altogether
        await rig.play(songs("a"))
        #expect(rig.player.playback.started)
        rig.player.onTick()
        rig.audio.currentTime = 0.2
        rig.player.onTick()
        rig.player.togglePlayPause()
        rig.player.stop()
        await rig.settle()
        #expect(!rig.music.calls.contains { $0.hasPrefix("report") || $0.hasPrefix("watchtime") })

        // Returning online reports the next play normally, and dropping offline mid-song gates watchtime pings
        rig.player.downloads.follow(online: true, metered: false)
        await rig.yieldToTasks()
        rig.audio.currentTime = 0
        await rig.play(songs("b"))
        rig.player.onTick()
        rig.audio.currentTime = 0.2
        rig.player.onTick()
        rig.player.downloads.follow(online: false, metered: false)
        await rig.yieldToTasks()
        rig.player.togglePlayPause()
        await rig.settle()
        #expect(!rig.music.calls.contains { $0.hasPrefix("watchtime") }, "paused flush skipped while offline")
        #expect(!rig.player.recorder.hasWatchTime, "no stalled tick needed while offline")

        // Coming back online flushes the kept stretches when the song stops
        rig.player.downloads.follow(online: true, metered: false)
        await rig.yieldToTasks()
        rig.player.stop()
        await rig.settle()
        await rig.yieldToTasks()
        let flushed = try #require(rig.music.calls.last { $0.hasPrefix("watchtime") })
        #expect(flushed.contains("final=1") && flushed.contains("st=0.000&et=0.200"))
    }

    @Test func coalescesWatchTimeTracksPowerDataVisibilityAndLocalPlayback() async {
        let rig = await started()
        rig.player.downloads.setOnScreen(true)
        await rig.play(songs("a"))
        #expect(!rig.player.coalescesWatchTime)

        rig.player.savingPower = true
        #expect(rig.player.coalescesWatchTime)
        rig.player.savingPower = false
        #expect(!rig.player.coalescesWatchTime)

        rig.player.downloads.follow(online: true, metered: false, constrained: true)
        #expect(rig.player.coalescesWatchTime)
        rig.player.downloads.follow(online: true, metered: false, constrained: false)
        #expect(!rig.player.coalescesWatchTime)

        rig.player.downloads.setOnScreen(false)
        #expect(rig.player.coalescesWatchTime)
        rig.player.downloads.setOnScreen(true)
        #expect(!rig.player.coalescesWatchTime)

        rig.player.downloads.index.songs["d"] = DownloadedSong(track: song("d"), stream: FakeMusic.stream("d"), added: .now)
        await rig.play(songs("d"))
        #expect(rig.player.coalescesWatchTime, "local download playback widens watchtime cadence")
    }
}
