import Foundation
import Testing
@testable import YTMCore
@testable import YTMPlayback

struct StreamChooserTests {
    @Test func takesTheAccountAsWithoutPremiumAfterThreeSongsWithout() async throws {
        let music = FakeMusic()
        let chooser = StreamChooser(music: music)
        for id in ["a", "b", "c"] {
            let stream = try await chooser.resolve(videoId: id, wantPremium: true, signedIn: true, quality: .high)
            #expect(!stream.isPremium)
        }
        #expect(chooser.status == .notPremium)
        music.set { $0.calls = [] }
        _ = try await chooser.resolve(videoId: "d", wantPremium: true, signedIn: true, quality: .high)
        #expect(music.calls.first == "stream d", "straight to the free stream")
    }

    @Test func playsPremiumAndCountsIt() async throws {
        let music = FakeMusic()
        music.set { $0.premium["a"] = true }
        let chooser = StreamChooser(music: music)
        let stream = try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high)
        #expect(stream.isPremium && chooser.status == .premium)
        let free = try await chooser.resolve(videoId: "b", wantPremium: true, signedIn: true, quality: .high)
        #expect(!free.isPremium && !music.calls.contains("stream b"), "a known account takes the web client's best")
    }

    @Test func saysWhetherThePremiumPathAnswered() async throws {
        let music = FakeMusic()
        music.set { $0.premium["p"] = true }
        let chooser = StreamChooser(music: music)
        let none = try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high)
        #expect(none.asked == StreamAsk(quality: .high, premiumPath: true), "no Premium formats is an answer")
        let premium = try await chooser.resolve(videoId: "p", wantPremium: true, signedIn: true, quality: .high)
        #expect(premium.asked == StreamAsk(quality: .high, premiumPath: true))
        music.set { $0.premiumFails = true }
        let failed = try await chooser.resolve(videoId: "b", wantPremium: true, signedIn: true, quality: .high)
        #expect(failed.asked == StreamAsk(quality: .high, premiumPath: false), "asked for again once it answers")
        let free = try await chooser.resolve(videoId: "c", wantPremium: false, signedIn: false, quality: .normal)
        #expect(free.asked == StreamAsk(quality: .normal, premiumPath: false))
        music.set { $0.lesser = ["d"] }
        let lesser = try await chooser.resolve(videoId: "d", wantPremium: false, signedIn: false, quality: .high)
        #expect(lesser.isLesser && lesser.asked == nil, "its copy waits for a better stream online")
    }

    @Test func fallsBackToTheFreeStreamWhenPremiumFails() async throws {
        let music = FakeMusic()
        music.set { $0.premiumFails = true }
        let chooser = StreamChooser(music: music)
        let stream = try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high)
        #expect(!stream.isPremium && music.calls == ["premium a", "suspect", "stream a"], "the player is checked sooner")
        music.set { $0.calls = [] }
        _ = try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high, reopening: true)
        #expect(music.calls == ["premium a", "stream a"], "a song opened again after a drop says nothing of Premium")
    }

    @Test func noAnswerOnThePremiumPathFailsAtOnceAndCountsNothing() async throws {
        let music = FakeMusic()
        music.set { $0.unreachable = true }
        let chooser = StreamChooser(music: music)
        for _ in 0..<PremiumCounters.maxErrors {
            await #expect(throws: YTMError(.network, "You're offline.")) {
                try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high)
            }
        }
        #expect(music.calls == Array(repeating: "premium a", count: PremiumCounters.maxErrors), "nor the free clients asked")
        music.set { $0.calls = [] }
        await #expect(throws: YTMError(.network, "You're offline.")) {
            try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: false)
        }
        await #expect(throws: YTMError(.network, "You're offline.")) {
            try await chooser.resolve(videoId: "a", wantPremium: false, signedIn: true, quality: .normal)
        }
        #expect(music.calls == ["premium a", "stream a", "stream a"], "a download asks the free clients, nothing the web client")
        music.set {
            $0.unreachable = false
            $0.calls = []
        }
        _ = try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high)
        #expect(music.calls.first == "premium a", "no cool-off")
    }

    @Test func uploadsPlayOnlySignedInThroughTheWebClientAndCountNothing() async throws {
        let music = FakeMusic()
        music.set { $0.premium["u"] = true }
        let chooser = StreamChooser(music: music)
        await #expect(throws: YTMError(.notSignedIn, "Sign in to play your uploads.")) {
            try await chooser.resolve(videoId: "u", wantPremium: false, signedIn: false, quality: .high, upload: true)
        }
        let stream = try await chooser.resolve(videoId: "u", wantPremium: true, signedIn: true, quality: .high, upload: true)
        #expect(music.calls == ["premium u"], "never the plain-URL clients")
        #expect(!stream.isPremium && chooser.status == .unknown, "an upload's 256 kbps copy says nothing of Premium")
        #expect(stream.asked == StreamAsk(quality: .high, premiumPath: true), "so cached uploads hit CachedStreams on replay")
        music.set { $0.calls = [] }
        _ = try await chooser.refresh(videoId: "u", wasPremium: false, itag: 251, cutOff: nil, signedIn: true, quality: .high, upload: true)
        #expect(music.calls == ["suspect", "premium u"], "a fresh URL comes the same way, the player script suspected")
    }

    @Test func aPlayerThatCantBePreparedIsNotCountedAsAPremiumError() async throws {
        let music = FakeMusic()
        music.set { $0.playerUnprepared = true }
        let chooser = StreamChooser(music: music)
        for id in ["a", "b", "c", "d"] {
            music.set { $0.calls = [] }
            let stream = try await chooser.resolve(videoId: id, wantPremium: true, signedIn: true, quality: .high)
            #expect(!stream.isPremium && music.calls == ["premium \(id)", "stream \(id)"], "no cool-off after three")
        }
    }

    @Test func downloadBatchStopsDoubleResolvingUnknownAccountWithoutMovingStatus() async throws {
        let music = FakeMusic()
        let chooser = StreamChooser(music: music)
        for id in ["a", "b", "c", "d", "e"] {
            _ = try await chooser.resolve(
                videoId: id, wantPremium: true, signedIn: true, quality: .high, counting: false, softSkip: true
            )
        }
        #expect(chooser.status == .unknown, "download resolves never change account Premium status")
        #expect(music.calls.filter { $0.hasPrefix("premium ") } == ["premium a", "premium b", "premium c"], "stops double-resolving after 3 misses")
        #expect(music.calls.filter { $0.hasPrefix("stream ") } == ["stream a", "stream b", "stream c", "stream d", "stream e"])
    }

    @Test func musicVideosNeverTriggerNonPremiumRecheck() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "premium-recheck-video-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let music = FakeMusic()
        let chooser = StreamChooser(music: music, recheckFile: file)
        chooser.seed(known: false, none: true)
        _ = try await chooser.resolve(videoId: "v", wantPremium: true, signedIn: true, quality: .high, video: true)
        #expect(music.calls == ["stream v"])
        // Taking a recheck saves the next one's time before the song resolves
        #expect(await StreamChooser.readRecheck(from: file) == nil, "no background Premium recheck on music videos")
    }

    @Test func persistedRecheckPreventsLaunchSpamForNonPremiumAccounts() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "premium-recheck-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let music = FakeMusic()
        let first = StreamChooser(music: music, recheckFile: file)
        for id in ["a", "b", "c"] {
            _ = try await first.resolve(videoId: id, wantPremium: true, signedIn: true, quality: .high)
        }
        #expect(first.status == .notPremium)
        let saved = await StreamChooser.readRecheck(from: file)
        #expect(saved != nil)

        music.set { $0.calls = [] }
        let second = StreamChooser(music: music, recheckFile: file)
        second.seed(known: false, none: true, recheckAt: saved)
        _ = try await second.resolve(videoId: "d", wantPremium: true, signedIn: true, quality: .high)
        #expect(music.calls == ["stream d"])
        #expect(await StreamChooser.readRecheck(from: file) == saved, "no recheck on launch while persisted timestamp is still ahead")
    }

    @MainActor
    @Test func knownNonPremiumAccountSkipsPreparePremium() async {
        let rig = Rig()
        rig.music.set { $0.signedIn = true }
        var settings = Settings()
        settings.noPremium = true
        rig.store.save(settings, to: .settings)
        _ = await started(rig)
        await rig.settle()
        #expect(!rig.music.calls.contains("prepare"))
    }

    @Test func staleRecheckCompletionIsIgnoredAfterReset() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "premium-recheck-epoch-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let music = FakeMusic()
        music.set {
            $0.premium["a"] = true
            $0.held = ["premium a"]
        }
        let chooser = StreamChooser(music: music, recheckFile: file)
        // Seed as non-Premium with due recheck, triggering background recheck on resolve
        chooser.seed(known: false, none: true, recheckAt: .distantPast)
        _ = try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high)
        try await waitFor { music.calls.contains("premium a") }

        // Account changes while recheck is still in flight
        chooser.reset()
        #expect(chooser.status == .unknown)
        music.release("premium a")
        for _ in 0..<50 { await Task.yield() }
        #expect(chooser.status == .unknown, "stale recheck from previous epoch does not overwrite status")
    }

    @MainActor
    @Test func qualityDowngradeDoesNotResetPersistedPremiumRecheck() async throws {
        let rig = await started()
        let future = Date.now.addingTimeInterval(12 * 60 * 60)
        rig.player.chooser.seed(known: false, none: true, recheckAt: future)
        let data = try JSONEncoder().encode(future)
        let file = try #require(rig.player.chooser.recheckFile)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)

        // Downgrading meteredQuality while quality stays High must keep premium-check.json intact
        rig.settings.value.quality = .high
        rig.settings.value.meteredQuality = .normal
        rig.player.apply(rig.settings.value)
        rig.settings.value.meteredQuality = .low
        rig.player.apply(rig.settings.value)
        #expect(await StreamChooser.readRecheck(from: file) != nil, "downgrade leaves persisted recheck intact")

        // Upgrading meteredQuality to High resets persisted recheck
        rig.settings.value.meteredQuality = .high
        rig.player.apply(rig.settings.value)
        #expect(await StreamChooser.readRecheck(from: file) == nil, "upgrade to High clears persisted recheck")
    }

    @Test func freeDoesNotAskWebClientsTwiceWhenPremiumAlreadyFailed() async {
        let music = FakeMusic()
        music.set {
            $0.premiumFails = true
            $0.refused = ["x"]
        }
        let chooser = StreamChooser(music: music)
        for _ in 0..<2 {
            await #expect(throws: YTMError(.unavailable, "Video unavailable")) {
                try await chooser.resolve(videoId: "x", wantPremium: true, signedIn: true, quality: .high)
            }
        }
        #expect(
            music.calls == ["premium x", "suspect", "stream x", "premium x", "suspect", "stream x"],
            "skips duplicate web fallback after premium failed, and does not cache a permanent refusal"
        )

        music.set {
            $0.calls = []
            $0.premiumFails = false
            $0.playerUnprepared = true
            $0.refused = ["y"]
        }
        await #expect(throws: YTMError(.unavailable, "Video unavailable")) {
            try await chooser.resolve(videoId: "y", wantPremium: true, signedIn: true, quality: .high)
        }
        #expect(music.calls == ["premium y", "stream y"], "skips duplicate web fallback when player was unprepared")
    }
}
