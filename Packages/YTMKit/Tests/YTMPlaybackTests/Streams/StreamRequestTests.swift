import Testing
@testable import YTMCore
@testable import YTMPlayback

struct StreamRequestTests {
    @Test func onlyTheSameAccountAndQualityShareLiveAudio() {
        let chooser = StreamChooser(music: FakeMusic())
        let high = chooser.transfers(signedIn: true, quality: .high)
        #expect(chooser.transfers(signedIn: true, quality: .high) === high)
        #expect(chooser.transfers(signedIn: false, quality: .high) !== high)
        #expect(chooser.transfers(signedIn: true, quality: .normal) !== high)
        chooser.reset()
        #expect(chooser.transfers(signedIn: true, quality: .high) !== high)
    }

    @Test(arguments: [false, true])
    func playbackJoinsADownloadButStillCountsPremium(premium: Bool) async throws {
        let music = FakeMusic()
        let hold = premium ? "premium a" : "a"
        music.set {
            $0.held = [hold]
            $0.premium["a"] = premium
        }
        defer { music.release(hold) }
        let chooser = StreamChooser(music: music)
        func request(counting: Bool) -> Task<ResolvedStream, any Error> {
            Task {
                try await chooser.resolve(videoId: "a", wantPremium: premium, signedIn: premium, quality: .high, counting: counting)
            }
        }
        let download = request(counting: false)
        try await waitFor { !music.calls.isEmpty }
        let playback = request(counting: true)
        try await waitFor {
            if premium { return await chooser.premiumRequests.waiterCount == 2 }
            return await chooser.plainRequests.waiterCount == 2
        }
        music.release(hold)
        let copy = try await download.value
        let stream = try await playback.value
        #expect(stream == copy && stream.isPremium == premium)
        #expect(chooser.status == (premium ? .premium : .unknown))
        #expect(music.calls == [premium ? "premium a" : "stream a"])
        _ = try await request(counting: true).value
        #expect(music.calls.count == 2, "a later request gets a fresh URL")
    }

    @Test func cancelledPlaybackLeavesTheDownloadRunningWithoutCountingIt() async throws {
        let music = FakeMusic()
        music.set {
            $0.held = ["premium a"]
            $0.premium["a"] = true
        }
        defer { music.release("premium a") }
        let chooser = StreamChooser(music: music)
        let playback = Task { try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high) }
        let download = Task { try await chooser.resolve(videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: false) }
        try await waitFor { await chooser.premiumRequests.waiterCount == 2 }
        playback.cancel()
        try await waitFor { await chooser.premiumRequests.waiterCount == 1 }
        music.release("premium a")
        await #expect(throws: CancellationError.self) { try await playback.value }
        let copy = try await download.value
        #expect(copy.isPremium && chooser.status == .unknown)
        #expect(music.calls == ["premium a"])
    }

    @Test func theAccountQualityAndRecoveryPathEachRequireAFreshAddress() async throws {
        let music = FakeMusic()
        music.set { $0.held = ["a"] }
        defer { music.release("a") }
        let chooser = StreamChooser(music: music)
        func request(_ quality: AudioQuality, signedIn: Bool = true, reopening: Bool = false) -> Task<ResolvedStream, any Error> {
            Task { try await chooser.resolve(videoId: "a", wantPremium: false, signedIn: signedIn, quality: quality, reopening: reopening) }
        }
        let first = request(.high)
        try await waitFor { music.calls.count == 1 }
        chooser.reset()
        let requests = [first, request(.high), request(.low), request(.high, signedIn: false), request(.high, reopening: true)]
        try await waitFor { music.calls.count == requests.count }
        music.release("a")
        for request in requests { _ = try await request.value }
    }

    @Test func missesFromAnOldAccountNeverMakeANewOneSkipPremium() async throws {
        let music = FakeMusic()
        let ids = (0..<PremiumCounters.notPremiumAfter).map { "old\($0)" }
        music.set { $0.held = Set(ids.map { "premium \($0)" }) }
        defer { for id in ids { music.release("premium \(id)") } }
        let chooser = StreamChooser(music: music)
        func download(_ id: String) -> Task<ResolvedStream, any Error> {
            Task {
                try await chooser.resolve(videoId: id, wantPremium: true, signedIn: true, quality: .high, counting: false, softSkip: true)
            }
        }
        let stale = ids.map(download)
        try await waitFor { music.calls.count == ids.count }
        chooser.reset()
        let fresh = download(ids[0])
        try await waitFor { music.calls.count == ids.count + 1 }
        for id in ids { music.release("premium \(id)") }
        for task in stale + [fresh] { _ = try await task.value }
        _ = try await download("new").value
        #expect(music.calls.contains("premium new"))
    }

    @Test func concurrentUploadResolvesCoalesceAndRefreshBypassesCoalescing() async throws {
        let music = FakeMusic()
        music.set {
            $0.held = ["premium u"]
            $0.premium["u"] = true
        }
        defer { music.release("premium u") }
        let chooser = StreamChooser(music: music)
        let first = Task { try await chooser.resolve(videoId: "u", wantPremium: true, signedIn: true, quality: .high, upload: true) }
        try await waitFor { !music.calls.isEmpty }
        let second = Task { try await chooser.resolve(videoId: "u", wantPremium: true, signedIn: true, quality: .high, upload: true) }
        try await waitFor { await chooser.premiumRequests.waiterCount == 2 }
        let refreshed = Task {
            try await chooser.refresh(videoId: "u", wasPremium: false, itag: 251, cutOff: nil, signedIn: true, quality: .high, upload: true)
        }
        try await waitFor { music.calls.filter { $0 == "premium u" }.count == 2 }
        music.release("premium u")
        let (a, b, fresh) = try await (first.value, second.value, refreshed.value)
        #expect(a == b && fresh == a)
        #expect(music.calls.filter { $0 == "premium u" }.count == 2, "two resolves coalesce while refresh asks afresh")
    }

    @Test func playbackDoesNotJoinUntrackedDownloadWhileDownloadJoinsTrackedPlayback() async throws {
        let music = FakeMusic()
        music.set {
            $0.held = ["premium a", "premium b"]
            $0.premium["a"] = true
            $0.premium["b"] = true
        }
        defer {
            music.release("premium a")
            music.release("premium b")
        }
        let chooser = StreamChooser(music: music)

        let downloadFirst = Task {
            try await chooser.resolve(
                videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: false, wantTracking: false
            )
        }
        try await waitFor { music.trackingFlags.count == 1 }
        let playbackAfter = Task {
            try await chooser.resolve(
                videoId: "a", wantPremium: true, signedIn: true, quality: .high, counting: true, wantTracking: true
            )
        }
        try await waitFor { music.trackingFlags.count == 2 }
        #expect(music.trackingFlags == [false, true], "playback never joins an untracked download resolve")
        music.release("premium a")
        _ = try await (downloadFirst.value, playbackAfter.value)

        music.set { $0.trackingFlags = [] }
        let playbackFirst = Task {
            try await chooser.resolve(
                videoId: "b", wantPremium: true, signedIn: true, quality: .high, counting: true, wantTracking: true
            )
        }
        try await waitFor { music.trackingFlags.count == 1 }
        let downloadAfter = Task {
            try await chooser.resolve(
                videoId: "b", wantPremium: true, signedIn: true, quality: .high, counting: false, wantTracking: false
            )
        }
        try await waitFor { await chooser.premiumRequests.waiterCount == 2 }
        #expect(music.trackingFlags == [true], "download coalesces onto the running tracked resolve")
        music.release("premium b")
        _ = try await (playbackFirst.value, downloadAfter.value)
    }
}
