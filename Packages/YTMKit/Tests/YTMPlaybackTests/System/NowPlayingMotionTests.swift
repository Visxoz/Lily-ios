import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import YTMCore
@testable import YTMPlayback

private final class FakeMotionLoader: MotionLoader {
    struct State {
        var spotify = false
        var kept: [String: URL] = [:]
        var downloadable: [String: URL] = [:]
        var held: Set<String> = []
        var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
        var calls: [String] = []
    }

    let state = Mutex(State())
    let sampleFrame: CGImage

    init() throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        sampleFrame = try #require(context.makeImage())
    }

    var calls: [String] { state.withLock(\.calls) }

    func set(_ change: @Sendable (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    func release(_ key: String) {
        let waiting = state.withLock { state in
            state.held.remove(key)
            return state.waiting.removeValue(forKey: key) ?? []
        }
        for continuation in waiting { continuation.resume() }
    }

    private func waitWhileHeld(_ key: String) async {
        guard state.withLock({ $0.held.contains(key) }) else { return }
        await withCheckedContinuation { continuation in
            let wait = state.withLock { state in
                guard state.held.contains(key) else { return false }
                state.waiting[key, default: []].append(continuation)
                return true
            }
            if !wait { continuation.resume() }
        }
    }

    var isSignedInToSpotify: Bool {
        get async { state.withLock(\.spotify) }
    }

    func source(_ shape: MotionShape, for track: Track, fetching: Bool, cellular: Bool) async -> MotionSource? {
        guard !track.isUpload, !track.isEpisode else { return nil }
        if fetching {
            state.withLock { $0.calls.append("source-net \(shape.rawValue) \(track.id)") }
            await waitWhileHeld("source \(shape.rawValue) \(track.id)")
        }
        guard let album = track.album else { return nil }
        return MotionSource(name: "\(album.id)-\(shape.rawValue)", shape: shape, track: track, canvas: false)
    }

    func kept(_ source: MotionSource) async -> URL? {
        state.withLock { $0.kept[source.name] }
    }

    func video(_ source: MotionSource, cellular: Bool) async -> URL? {
        state.withLock { $0.calls.append("video \(source.name)") }
        await waitWhileHeld("video \(source.name)")
        guard !Task.isCancelled else { return nil }
        return state.withLock {
            if let url = $0.downloadable[source.name] {
                $0.kept[source.name] = url
                return url
            }
            return nil
        }
    }

    func still(_ source: MotionSource, fetching: Bool, cellular: Bool) async -> CGImage? {
        let kept = state.withLock { state -> Bool in
            if fetching { state.calls.append("still-net \(source.name)") }
            return state.kept[source.name] != nil
        }
        return kept || fetching ? sampleFrame : nil
    }
}

@MainActor
struct NowPlayingMotionTests {
    private func makeCenter(visible: Bool = false, settle: Duration = .zero) async throws -> (Rig, NowPlayingCenter, FakeMotionLoader) {
        let rig = await started()
        let loader = try FakeMotionLoader()
        let center = NowPlayingCenter(player: rig.player, motionLoader: loader, supportedShapes: [.tall, .square], publishToSystem: false)
        center.motionSettleDelay = settle
        rig.player.nowPlaying = center
        if visible { rig.player.setNowPlayingVisible(true) }
        return (rig, center, loader)
    }

    @Test func backgroundPlaybackNeverEagerlyDownloadsSquareOrTallClipsOrStills() async throws {
        let (_, center, loader) = try await makeCenter(visible: false)
        let tallURL = URL(filePath: "/tmp/ALB-tall.mp4")
        let squareURL = URL(filePath: "/tmp/ALB-square.mp4")
        loader.set {
            $0.downloadable["ALB-tall"] = tallURL
            $0.downloadable["ALB-square"] = squareURL
        }
        let track = song("a", album: "ALB")
        center.showMotion(of: track, .on, fetching: true)
        await center.motion?.value

        #expect(loader.calls.isEmpty, "zero eager video or preview-still downloads while Now Playing is hidden")
        #expect(center.motionHandlers[.tall]?.id == "ALB-tall")
        #expect(center.motionHandlers[.square]?.id == "ALB-square")

        // Invoking Lock Screen's lazy square handler downloads on demand without fetching a separate preview JPEG
        let fetched = await center.motionHandlers[.square]?.handlers.video()
        #expect(fetched == squareURL)
        #expect(loader.calls == ["video ALB-square"], "no eager still JPEG fetched for square")

        // Second invocation reads from kept disk copy with zero extra downloads
        let cached = await center.motionHandlers[.square]?.handlers.video()
        #expect(cached == squareURL)
        #expect(loader.calls == ["video ALB-square"])
    }

    @Test func visibleNowPlayingEagerlyFetchesTallOnlyAndKeepsSquareLazy() async throws {
        let (rig, center, loader) = try await makeCenter(visible: true)
        let tallURL = URL(filePath: "/tmp/ALB-tall.mp4")
        let squareURL = URL(filePath: "/tmp/ALB-square.mp4")
        loader.set {
            $0.downloadable["ALB-tall"] = tallURL
            $0.downloadable["ALB-square"] = squareURL
        }
        let track = song("a", album: "ALB")
        center.showMotion(of: track, .on, fetching: true)
        await center.motion?.value

        #expect(rig.player.motionClip?.file == tallURL)
        #expect(loader.calls.contains("video ALB-tall"), "tall downloads eagerly when Now Playing is visible")
        #expect(!loader.calls.contains("video ALB-square"), "square stays lazy even when Now Playing is visible")
        #expect(!loader.calls.contains("still-net ALB-square"), "square still JPEG is never fetched")
    }

    @Test func openingNowPlayingLaterTriggersTallFetch() async throws {
        let (rig, center, loader) = try await makeCenter(visible: false)
        let tallURL = URL(filePath: "/tmp/ALB-tall.mp4")
        loader.set { $0.downloadable["ALB-tall"] = tallURL }
        let track = song("a", album: "ALB")
        await rig.play([track])
        await center.motion?.value
        #expect(loader.calls.isEmpty, "hidden at start, zero motion downloads")

        rig.player.setNowPlayingVisible(true)
        await center.motion?.value
        #expect(rig.player.motionClip?.file == tallURL)
        #expect(loader.calls.contains("video ALB-tall"))
    }

    @Test func rapidSkippingDuringSettleDelayDownloadsZeroMotionBytes() async throws {
        let (rig, center, loader) = try await makeCenter(visible: true, settle: .seconds(30))
        loader.set {
            $0.downloadable["A-tall"] = URL(filePath: "/tmp/A-tall.mp4")
            $0.downloadable["B-tall"] = URL(filePath: "/tmp/B-tall.mp4")
        }
        center.showMotion(of: song("1", album: "A"), .on, fetching: true)
        await rig.yieldToTasks()
        center.motionSettleDelay = .zero
        center.showMotion(of: song("2", album: "B"), .on, fetching: true)
        await center.motion?.value

        #expect(!loader.calls.contains("video A-tall"), "skipped track A downloaded nothing")
        #expect(loader.calls.contains("video B-tall"), "settled track B downloaded tall clip")
    }

    @Test func dismissingNowPlayingMidDownloadStillPublishesLazyLockScreenHandlers() async throws {
        let (rig, center, loader) = try await makeCenter(visible: true)
        let tallURL = URL(filePath: "/tmp/ALB-tall.mp4")
        let squareURL = URL(filePath: "/tmp/ALB-square.mp4")
        loader.set {
            $0.downloadable["ALB-tall"] = tallURL
            $0.downloadable["ALB-square"] = squareURL
            $0.held = ["video ALB-tall"]
        }
        let track = song("a", album: "ALB")
        await rig.play([track])
        for _ in 0..<1000 {
            guard !loader.calls.contains("video ALB-tall") else { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(loader.calls.contains("video ALB-tall"))
        #expect(rig.player.motionClip?.file == nil, "eager tall download still in flight")
        #expect(center.motionHandlers[.square] == nil, "square not yet published while tall was downloading")

        rig.player.setNowPlayingVisible(false)
        loader.release("video ALB-tall")
        await center.motion?.value

        #expect(center.motionHandlers[.tall]?.id == "ALB-tall", "lazy tall handler published after dismiss")
        #expect(center.motionHandlers[.square]?.id == "ALB-square", "lazy square handler published after dismiss")
        #expect(await center.motionHandlers[.tall]?.handlers.video() == tallURL)
        #expect(await center.motionHandlers[.square]?.handlers.video() == squareURL)
    }

    @Test func openingNowPlayingBeforeFirstSoundRespectsDeferredStart() async throws {
        let (rig, center, loader) = try await makeCenter(visible: false)
        let tallURL = URL(filePath: "/tmp/ALB-tall.mp4")
        loader.set { $0.downloadable["ALB-tall"] = tallURL }
        rig.player.afterStartDelay = .seconds(10)
        let track = song("a", album: "ALB")
        rig.player.play([track])
        await rig.player.resolving?.value

        rig.player.setNowPlayingVisible(true)
        await center.motion?.value
        #expect(loader.calls.isEmpty, "zero network motion fetches before first sound")
        #expect(rig.player.motionClip?.file == nil)

        await rig.soundStarts()
        await center.motion?.value
        #expect(loader.calls.contains("video ALB-tall"), "fetches once sound starts")
        #expect(rig.player.motionClip?.file == tallURL)
    }

    @Test func staleLazyHandlersAbortOnTrackChangeAnimatedArtOffAndMidResolveChange() async throws {
        let (_, center, loader) = try await makeCenter(visible: false)
        let squareA = URL(filePath: "/tmp/A-square.mp4")
        let tallC = URL(filePath: "/tmp/C-tall.mp4")
        loader.set {
            $0.downloadable["A-square"] = squareA
            $0.downloadable["C-tall"] = tallC
        }
        let trackA = song("a", album: "A")
        let trackB = song("b", album: "B")
        let trackC = song("c", album: "C")

        center.show(trackA, duration: 200, animatedArt: .on, fetching: true)
        await center.motion?.value
        let staleA = try #require(center.motionHandlers[.square]?.handlers)
        center.show(trackB, duration: 200, animatedArt: .on, fetching: true)
        await center.motion?.value
        #expect(await staleA.video() == nil)
        #expect(await staleA.preview() == nil)
        #expect(!loader.calls.contains("video A-square"), "aborted before downloading stale track's clip")

        loader.set { $0.spotify = true }
        center.show(trackC, duration: 200, animatedArt: .on, fetching: true)
        await center.motion?.value
        let staleC = try #require(center.motionHandlers[.tall]?.handlers)
        center.showMotion(of: trackC, .off, fetching: true)
        #expect(await staleC.video() == nil)
        #expect(await staleC.preview() == nil)
        #expect(!loader.calls.contains("source-net tall c"), "aborted before resolveSource when animatedArt is off")

        loader.set { $0.held = ["source tall c"] }
        center.show(trackC, duration: 200, animatedArt: .on, fetching: true)
        await center.motion?.value
        let midFlightC = try #require(center.motionHandlers[.tall]?.handlers)
        let request = Task { await midFlightC.video() }
        for _ in 0..<1000 {
            guard !loader.calls.contains("source-net tall c") else { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        center.show(trackB, duration: 200, animatedArt: .on, fetching: true)
        loader.release("source tall c")
        #expect(await request.value == nil)
        #expect(!loader.calls.contains("video C-tall"), "aborted before video download after track changed mid-resolve")
        await center.motion?.value
    }

    @Test func dismissingNowPlayingWithNoTallClipCausesZeroChurnAndStopCancelsInFlightMotion() async throws {
        let (rig, center, loader) = try await makeCenter(visible: true)
        let squareURL = URL(filePath: "/tmp/ALB-square.mp4")
        loader.set { $0.downloadable["ALB-square"] = squareURL }
        let track = song("a", album: "ALB")
        await rig.play([track])
        await center.motion?.value
        #expect(rig.player.motionClip == nil, "no tall video downloadable")
        #expect(center.motionHandlers[.square]?.id == "ALB-square")
        #expect(!center.motionTallFetched, "failed eager tall tracked separately from lazy square")

        let callsBeforeHide = loader.calls
        rig.player.setNowPlayingVisible(false)
        await rig.yieldToTasks()
        #expect(center.motion == nil, "hiding when no eager tall fetch is running starts nothing")
        #expect(loader.calls == callsBeforeHide, "zero Lock Screen churn or re-fetches on dismiss")

        // Reopening later when tall becomes available (e.g. back on Wi-Fi) retries tall cleanly
        let tallURL = URL(filePath: "/tmp/ALB-tall.mp4")
        loader.set { $0.downloadable["ALB-tall"] = tallURL }
        rig.player.setNowPlayingVisible(true)
        await center.motion?.value
        #expect(rig.player.motionClip?.file == tallURL)

        // stop() cancels an in-flight eager motion download and clears partial still-only clip
        loader.set {
            $0.downloadable["B-tall"] = URL(filePath: "/tmp/B-tall.mp4")
            $0.held = ["video B-tall"]
        }
        await rig.play([song("b", album: "B")])
        for _ in 0..<1000 {
            guard !loader.calls.contains("video B-tall") else { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let inFlight = try #require(center.motion)
        rig.player.stop()
        #expect(inFlight.isCancelled, "stop cancels in-flight motion task")
        #expect(center.motion == nil && rig.player.motionClip == nil)
        loader.release("video B-tall")
    }
}
