import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct RefusedSongsTests {
    private let gone = YTMError(.unavailable, "Video unavailable")

    @Test func forgetsARefusalAfterAnHourAndTheOldestWhenFull() {
        let now = ContinuousClock.now
        var refused = RefusedSongs()
        refused.insert("a", gone, at: now)
        #expect(refused.refusal(of: "a", at: now + .seconds(59 * 60)) == gone)
        #expect(refused.refusal(of: "a", at: now + RefusedSongs.keptFor) == nil)

        for index in 0..<RefusedSongs.limit { refused.insert("\(index)", gone, at: now + .seconds(index + 1)) }
        #expect(refused.refusal(of: "a", at: now + .seconds(200)) == nil, "the oldest made room")
        #expect(refused.refusal(of: "0", at: now + .seconds(200)) == gone)
        refused.remove("0")
        #expect(refused.refusal(of: "0", at: now + .seconds(200)) == nil)
        refused.clear()
        #expect(refused.refusal(of: "1", at: now + .seconds(200)) == nil && refused.epoch == 1, "refusals asked for meanwhile are dropped")
    }

    @Test func keepsOnlyRefusalsForGood() async {
        let music = FakeMusic()
        music.set {
            $0.refused = ["x"]
            $0.failing = ["y"]
        }
        let chooser = StreamChooser(music: music)
        for _ in 0..<2 {
            await #expect(throws: gone) { try await chooser.resolve(videoId: "x", wantPremium: false, signedIn: false, quality: .high) }
            await #expect(throws: YTMError.self) { try await chooser.resolve(videoId: "y", wantPremium: false, signedIn: false, quality: .high) }
        }
        #expect(music.calls == ["stream x", "stream y", "stream y"], "one that might play later is asked again")

        chooser.reset()
        _ = try? await chooser.resolve(videoId: "x", wantPremium: false, signedIn: false, quality: .high)
        #expect(music.calls.last == "stream x", "another account gets a real try")
    }

    @Test func asksTheWebClientAgainWhenOnlyThePlainClientsRefused() async throws {
        let music = FakeMusic()
        music.set { $0.refused = ["x"] }
        let chooser = StreamChooser(music: music)
        _ = try await chooser.resolve(videoId: "x", wantPremium: true, signedIn: true, quality: .high)
        #expect(music.calls == ["premium x", "stream x", "premium x"], "no Premium formats is no refusal")
    }

    @Test func asksTheWebClientOnceWhenItRefusedForGood() async {
        let music = FakeMusic()
        music.set {
            $0.refused = ["x"]
            $0.webRefused = ["x"]
        }
        let chooser = StreamChooser(music: music)
        for _ in 0..<2 {
            await #expect(throws: gone) { try await chooser.resolve(videoId: "x", wantPremium: true, signedIn: true, quality: .high) }
        }
        #expect(music.calls == ["premium x", "stream x"], "its refusal stands, and is kept")
    }

    @Test func dropsARefusalLandingAfterTheAccountChanged() async {
        let music = FakeMusic()
        music.set {
            $0.refused = ["x"]
            $0.held = ["x"]
        }
        let chooser = StreamChooser(music: music)
        let pending = Task { try? await chooser.resolve(videoId: "x", wantPremium: false, signedIn: false, quality: .high) }
        for _ in 0..<1000 {
            guard !music.calls.contains("stream x") else { break }
            await Task.yield()
        }
        chooser.reset()
        music.release("x")
        _ = await pending.value
        _ = try? await chooser.resolve(videoId: "x", wantPremium: false, signedIn: false, quality: .high)
        #expect(music.calls == ["stream x", "stream x"], "the old account's refusal wasn't kept")
    }

    @Test func keepsNoRefusalTheWebClientFailedForAnotherReason() async {
        let music = FakeMusic()
        music.set {
            $0.refused = ["x"]
            $0.premiumFails = true
        }
        let chooser = StreamChooser(music: music)
        for _ in 0..<2 { _ = try? await chooser.resolve(videoId: "x", wantPremium: false, signedIn: true, quality: .high) }
        #expect(music.calls.filter { $0 == "stream x" }.count == 2, "signed in, the web client may yet play it")
    }

    @MainActor @Test func aQueueSkipsASongRefusedForGoodWithoutAskingAgain() async {
        let rig = await started()
        rig.music.set { $0.refused = ["x"] }
        var toasts = rig.player.toasts.makeAsyncIterator()
        rig.player.play(songs("a", "x", "b"))
        await rig.settle()
        // Resolves x ahead, which YouTube refuses
        await rig.soundStarts()
        rig.player.handle(.finished)
        await rig.settle()
        #expect(await toasts.next() == "Couldn't play “Song x”: Video unavailable")
        #expect(rig.player.current?.id == "b" && rig.player.playback.failures == 1)

        rig.player.previous()
        await rig.settle()
        #expect(rig.player.current?.id == "b" && rig.player.playback.failures == 1, "skipped as a fresh refusal")
        #expect(rig.music.calls.filter { $0 == "stream x" }.count == 1, "asked once")

        rig.player.jump(to: 1)
        await rig.settle()
        #expect(rig.music.calls.filter { $0 == "stream x" }.count == 2, "a song chosen gets a real try")
    }
}
