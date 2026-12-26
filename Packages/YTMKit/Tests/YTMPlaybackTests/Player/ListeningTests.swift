import Foundation
import Network
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

@MainActor
struct ListeningTests {
    private let session = FakeListeningSession()
    private let song = RecognisedSong(title: "Song", artist: "Band", album: "", artwork: nil)

    private func playing() async -> Rig {
        let rig = await started().play(songs("a", "b"))
        rig.player.listeningSession = session
        return rig
    }

    private func casting() async -> Rig {
        let rig = await playing()
        let connection = NWConnection(host: .ipv4(.loopback), port: 8009, using: .tcp)
        var link = CastLink(session: CastSession(connection, rejoining: nil))
        link.hold(at: 10, .playing)
        rig.player.castLink = link
        return rig
    }

    private func listen(_ rig: Rig, _ during: @escaping @MainActor @Sendable () async -> Void = {}) async throws {
        try await rig.player.whileListening(lost: {}) { await during() }
    }

    private func makeRecogniser(
        _ rig: Rig, allowed: Bool = true, hear: @escaping @Sendable () async throws -> RecognisedSong?
    ) -> SongRecogniser {
        SongRecogniser(player: rig.player, allowed: { allowed }, hear: hear, find: { _ in
            let early = await rig.player.isPlaying
            #expect(!early, "the music waits for the search")
            return YTMPlaybackTests.song("found")
        })
    }

    /// Hears nothing until cancelled
    private nonisolated static let onAndOn: @Sendable () async throws -> RecognisedSong? = {
        try await Task.sleep(for: .seconds(60))
        return nil
    }

    @Test func pausesTheMusicAndBringsItBack() async throws {
        let rig = await playing()
        try await listen(rig) { #expect(!rig.player.isPlaying) }
        #expect(rig.player.isPlaying && rig.audio.log.last == "resume")
        #expect(session.log == ["begin", "end"])
    }

    @Test func leavesPausedMusicPaused() async throws {
        let rig = await playing()
        rig.player.setPaused(true)
        try await listen(rig)
        #expect(!rig.player.isPlaying && session.log == ["begin", "end"])
    }

    @Test func unpluggingMeanwhileLeavesItPausedUnlessSettingsSayOtherwise() async throws {
        let rig = await playing()
        rig.settings.value.pauseOnUnplug = false
        try await listen(rig) { rig.player.outputUnplugged() }
        #expect(rig.player.isPlaying)
        rig.settings.value.pauseOnUnplug = true
        try await listen(rig) { rig.player.outputUnplugged() }
        #expect(!rig.player.isPlaying)
    }

    @Test func theSleepTimerEndingMeanwhileLeavesItPaused() async throws {
        let rig = await playing()
        try await listen(rig) {
            rig.player.setSleepTimer(.at(Date.now.addingTimeInterval(0.02)))
            await until { rig.player.sleepTimer == nil }
        }
        #expect(rig.player.sleepTimer == nil && !rig.player.isPlaying)
    }

    @Test func aPauseSincePlayingAgainStands() async throws {
        let rig = await playing()
        try await listen(rig) {
            rig.player.setPaused(false)
            rig.player.setPaused(true)
        }
        #expect(!rig.player.isPlaying)
    }

    @Test func aCallMeanwhileKeepsTheResumeForItsEnd() async throws {
        let rig = await playing()
        try await listen(rig) {
            #expect(rig.player.pauseForInterruption())
            #expect(!rig.player.pauseForInterruption(), "a second notice keeps the first's")
        }
        #expect(!rig.player.isPlaying)
    }

    @Test func castingPausesAndGoesOnTheDevice() async throws {
        let rig = await casting()
        try await listen(rig) { #expect(rig.player.castLink?.state == .paused) }
        #expect(rig.player.castLink?.state == .playing && rig.player.isPlaying)
        #expect(session.log == ["begin", "end"])
        try await listen(rig) {
            rig.player.setPaused(false)
            rig.player.setPaused(true)
        }
        #expect(!rig.player.isPlaying, "a pause there stands too")
    }

    @Test func castingEndingMeanwhileLeavesThePhonePaused() async throws {
        let rig = await casting()
        try await listen(rig) { rig.player.stopCasting() }
        #expect(rig.player.castLink == nil && !rig.player.isPlaying)
        #expect(session.log == ["begin", "end"])
    }

    @Test func aRefusedMicrophoneBringsTheMusicBack() async throws {
        let rig = await playing()
        session.available = false
        await #expect(throws: AudioFailure.microphone) { try await listen(rig) }
        #expect(rig.player.isPlaying && session.log == ["begin", "end"])
    }

    @Test func aMatchIsShownWithItsTrack() async {
        let rig = await playing()
        let recogniser = makeRecogniser(rig) { [song] in song }
        recogniser.start()
        #expect(recogniser.state == .listening)
        await until { recogniser.state != .listening }
        #expect(recogniser.state == .matched(song, YTMPlaybackTests.song("found")))
        #expect(rig.player.isPlaying)
    }

    @Test func startingAgainWaitsForTheMicrophoneBack() async {
        let rig = await playing()
        let recogniser = makeRecogniser(rig, hear: Self.onAndOn)
        recogniser.start()
        await until { session.log == ["begin"] }
        recogniser.cancel()
        #expect(recogniser.state == .idle)
        recogniser.start()
        await until { session.log.count == 3 }
        #expect(session.log == ["begin", "end", "begin"] && recogniser.state == .listening)
        recogniser.cancel()
        await until { rig.player.isPlaying }
        #expect(session.log == ["begin", "end", "begin", "end"] && recogniser.state == .idle)
    }

    @Test func closingAtOnceNeverTakesTheSession() async {
        let rig = await playing()
        rig.player.listenDelay = .seconds(60)
        let recogniser = makeRecogniser(rig, hear: Self.onAndOn)
        recogniser.start()
        await until { !rig.player.isPlaying }
        recogniser.cancel()
        await until { rig.player.isPlaying }
        #expect(rig.player.isPlaying && !session.log.contains("begin"))
    }

    @Test func losingTheSessionStopsListening() async {
        let rig = await playing()
        let recogniser = makeRecogniser(rig, hear: Self.onAndOn)
        recogniser.start()
        await until { session.log == ["begin"] }
        session.lose()
        #expect(recogniser.state == .idle)
        await until { session.log.count == 2 }
        #expect(session.log == ["begin", "end"])
    }

    @Test func aDeniedMicrophoneLeavesTheMusicAlone() async {
        let rig = await playing()
        let recogniser = makeRecogniser(rig, allowed: false, hear: Self.onAndOn)
        recogniser.start()
        await until { recogniser.state != .listening }
        #expect(recogniser.state == .microphoneDenied)
        #expect(rig.player.isPlaying && session.log.isEmpty && !rig.audio.log.contains("pause"))
    }
}
