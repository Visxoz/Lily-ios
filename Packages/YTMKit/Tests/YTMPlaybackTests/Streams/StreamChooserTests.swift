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
}
