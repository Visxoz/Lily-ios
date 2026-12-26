import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import YTMCore

/// A tiny opaque frame, enough to stand in for a downloaded still
func sampleStill() throws -> CGImage {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    return try #require(context.makeImage())
}

@Suite final class MotionArtworkTests: Sendable {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func namesClipsInsideTheirFolderOnly() {
        #expect(MotionArtwork.clipName("MPREb_4pL8gzRtw1p", "tall") == "MPREb_4pL8gzRtw1p-tall")
        #expect(MotionArtwork.clipName("../../x/y", "square") == "xy-square")
        #expect(MotionArtwork.clipName("/..", "canvas") == nil)
    }

    @Test func trimsTheClipsUsedLongestAgoButNeverTheOneJustKept() throws {
        // Kept is the oldest, so only its being kept saves it.
        let names = ["kept", "old", "newer", "newest"]
        for (age, name) in names.enumerated() {
            let file = folder.appending(path: "\(name).mp4")
            try Data(count: 100).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(age))], ofItemAtPath: file.path)
        }
        // A still goes with its clip, even one used since, and is kept with it.
        for (age, name) in [(0.0, "kept"), (2.5, "old")] {
            let still = folder.appending(path: "\(name).jpg")
            try Data(count: 10).write(to: still)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: age)], ofItemAtPath: still.path)
        }
        try Data(count: 500).write(to: folder.appending(path: "token"))
        MotionArtwork.trim(folder, keeping: folder.appending(path: "kept.jpg"), limit: 250)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(left == ["kept.jpg", "kept.mp4", "newest.mp4", "token"])
    }

    @Test func placesClipAtomicallyOverExistingFile() throws {
        let kept = folder.appending(path: "x-square.mp4")
        let incoming = folder.appending(path: "incoming.mp4")
        try Data(count: 10).write(to: kept)
        try Data(count: 20).write(to: incoming)
        try MotionArtwork.place(incoming, at: kept)
        #expect(try Data(contentsOf: kept).count == 20)
        #expect(!FileManager.default.fileExists(atPath: incoming.path(percentEncoded: false)))
    }

    @Test func keptIsOnlyAClipAlreadyOnThePhone() async throws {
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let track = Track(id: "t", title: "t", album: AlbumRef(id: "MPREb_x", name: "x"))
        let tall = try #require(await motion.source(.tall, for: track, fetching: false, cellular: false))
        let square = try #require(await motion.source(.square, for: track, fetching: false, cellular: false))
        #expect(tall.name == "MPREb_x-tall" && square.name == "MPREb_x-square")
        #expect(await motion.kept(tall) == nil)
        let file = folder.appending(path: "MPREb_x-tall.mp4")
        try Data(count: 10).write(to: file)
        #expect(await motion.kept(tall) == file)
        #expect(await motion.kept(square) == nil)
        #expect(await motion.source(.tall, for: Track(id: "u", title: "u"), fetching: false, cellular: false) == nil)
    }

    @Test func clearingTakesOnlyClipsAndStillsNeverTheMissesOrSignIns() async throws {
        let kept = ["misses.json", "token", "spotify.json"]
        for name in kept + ["x-canvas3x4.mp4", "x-canvas3x4.jpg"] { try Data("x".utf8).write(to: folder.appending(path: name)) }
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let counted = await motion.clipBytes()
        #expect(counted > 0 && counted < folder.folderBytes(), "only the clip and its still count")
        await motion.clearClips()
        #expect(await motion.clipBytes() == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).sorted() == kept.sorted())
    }

    @Test func concurrentStillsShareOneDownloadAndTrimOnlyAtTheInterval() async throws {
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let stillURL = try #require(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/a/480x640bb.webp"))
        let outFile = folder.appending(path: "a-tall.jpg")
        let sample = try sampleStill()
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let (release, openRelease) = AsyncStream<Void>.makeStream()
        let runs = Mutex(0)

        let first = Task {
            await motion.fetchStill(stillURL, to: outFile, cellular: false) { _, _, _, _ in
                runs.withLock { $0 += 1 }
                markStarted.yield()
                for await _ in release { break }
                return sample
            }
        }
        for await _ in started { break }
        let second = Task {
            await motion.fetchStill(stillURL, to: outFile, cellular: true) { _, _, _, _ in
                runs.withLock { $0 += 1 }
                return sample
            }
        }
        try await waitFor { await motion.stillDownloads.waiterCount == 2 }
        openRelease.finish()
        let images = await [first.value, second.value]
        let runCount = runs.withLock(\.self)
        #expect(images[0]?.width == 4 && images[1]?.width == 4)
        #expect(runCount == 1, "simultaneous still fetches share one download")

        // Stills only trim periodically rather than enumerating the folder on every tiny write
        await motion.resetStillTrimCount()
        for _ in 1..<MotionArtwork.stillTrimInterval {
            let trims = await motion.shouldTrimAfterStill()
            #expect(!trims)
        }
        let trimsOnInterval = await motion.shouldTrimAfterStill()
        #expect(trimsOnInterval)
    }

    @Test(arguments: [
        Track(id: "t", title: "t", album: AlbumRef(id: "MPREb_x", name: "x"), isUpload: true),
        Track(
            id: "ep1", title: "Episode 1", artists: [ArtistRef(id: nil, name: "Host")],
            album: AlbumRef(id: "MPREb_show", name: "Show"), episode: "12 min"
        ),
    ])
    func uploadsAndEpisodesHaveNone(track: Track) async {
        let motion = MotionArtwork(directory: folder, storefront: "us")
        for shape in MotionShape.allCases {
            #expect(await motion.source(shape, for: track, fetching: true, cellular: false) == nil)
        }
    }

    /// `misses.json` once a save satisfying `landed` has reached disk, nil if none does within five seconds
    private func savedMisses(in folder: URL, until landed: ([String: Date]) -> Bool) async -> [String: Date]? {
        let file = folder.appending(path: "misses.json")
        for _ in 0..<250 {
            if let data = try? Data(contentsOf: file),
               let saved = try? JSONDecoder().decode([String: Date].self, from: data),
               landed(saved) {
                return saved
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    @Test func persistsNegativeLookupsAcrossInstancesAndExpiresTTL() async throws {
        let now = Date.now
        let first = MotionArtwork(directory: folder, storefront: "us", missSaveDelay: .milliseconds(10))
        await first.ensureMissesLoaded()
        await first.recordLoadedMiss("MPREb_missed", now: now)
        _ = try #require(await savedMisses(in: folder) { $0["MPREb_missed"] != nil })

        let missesFile = folder.appending(path: "misses.json")

        // Fresh instance loads persisted miss and skips network lookup
        let second = MotionArtwork(directory: folder, storefront: "us")
        #expect(await second.isMissed("MPREb_missed", now: now.addingTimeInterval(60)))
        let known = await second.lookup("MPREb_missed") {
            Issue.record("A saved miss shouldn't be searched again")
            return nil
        }
        #expect(known?.isEmpty == true)

        // Past the 14-day TTL, the miss expires cleanly
        let expiredAt = now.addingTimeInterval(MotionArtwork.missTTL + 1)
        let third = MotionArtwork(directory: folder, storefront: "us")
        #expect(!(await third.isMissed("MPREb_missed", now: expiredAt)))
        #expect(!(await second.isMissed("MPREb_missed", now: expiredAt)))

        // Corrupt misses.json is tolerated without failing
        try Data("{not json".utf8).write(to: missesFile)
        let fourth = MotionArtwork(directory: folder, storefront: "us")
        #expect(!(await fourth.isMissed("MPREb_missed")))
    }

    @Test func evictsLeastRecentlyUsedPersistedMissesAtLimit() async throws {
        let now = Date.now
        let motion = MotionArtwork(directory: folder, storefront: "us", missSaveDelay: .milliseconds(50))
        await motion.ensureMissesLoaded()
        for index in 0..<MotionArtwork.missLimit {
            await motion.recordLoadedMiss("k\(index)", now: now)
        }
        // Touch k0 so k1 becomes the least recently used key
        #expect(await motion.isMissed("k0", now: now))
        await motion.recordLoadedMiss("overflow", now: now)

        #expect(await motion.isMissed("k0", now: now))
        #expect(!(await motion.isMissed("k1", now: now)))
        #expect(await motion.isMissed("overflow", now: now))

        let saved = try #require(await savedMisses(in: folder) { $0["overflow"] != nil })
        #expect(saved.count == MotionArtwork.missLimit)
        #expect(saved["k0"] != nil && saved["k1"] == nil && saved["overflow"] != nil)
    }

    @Test func migratesSpotifyConfigFromLegacyCachesPath() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let cache = root.appending(path: "cache", directoryHint: .isDirectory)
        let durable = root.appending(path: "durable", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let legacyFile = cache.appending(path: "spotify.json")
        let durableFile = durable.appending(path: "spotify.json")
        let expected = SpotifyCanvas.Config(version: 19, secret: "abc", search: String(repeating: "a", count: 64))
        try JSONEncoder().encode(expected).write(to: legacyFile)

        let loaded = await SpotifyCanvas.load(durableFile, legacyFile: legacyFile)
        #expect(loaded == expected)
        #expect(FileManager.default.fileExists(atPath: durableFile.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path(percentEncoded: false)))
    }

    @Test func forgetCanvasesCancelsInFlightAndNeverPoisonsMisses() async throws {
        let motion = MotionArtwork(directory: folder, storefront: "us")
        await motion.ensureMissesLoaded()
        await motion.recordLoadedMiss("spotify stale")
        await motion.recordLoadedMiss("MPREb_keep")

        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let cancelled = Mutex(false)

        let inFlight = Task {
            await motion.lookup("spotify racing") {
                await withTaskCancellationHandler {
                    markStarted.yield()
                    markStarted.finish()
                    try? await Task.sleep(for: .seconds(60))
                    // Return an empty miss map even after cancellation to verify stale lookups never poison misses
                    return [:] as [MotionShape: MotionCover]
                } onCancel: {
                    cancelled.withLock { $0 = true }
                }
            }
        }

        for await _ in started {}
        await motion.forgetCanvases()

        #expect(await inFlight.value == nil)
        let wasCancelled = cancelled.withLock(\.self)
        #expect(wasCancelled)
        #expect(!(await motion.isMissed("spotify racing")))
        #expect(!(await motion.isMissed("spotify stale")))
        #expect(await motion.isMissed("MPREb_keep"))
    }

    @Test func debouncesRapidMissWrites() async throws {
        let missesFile = folder.appending(path: "misses.json")
        let motion = MotionArtwork(directory: folder, storefront: "us", missSaveDelay: .milliseconds(80))
        await motion.ensureMissesLoaded()
        await motion.recordLoadedMiss("m1")
        await motion.recordLoadedMiss("m2")
        await motion.recordLoadedMiss("m3")
        #expect(!FileManager.default.fileExists(atPath: missesFile.path(percentEncoded: false)))

        let saved = try #require(await savedMisses(in: folder) { _ in true })
        #expect(Set(saved.keys) == ["m1", "m2", "m3"])
    }

    @Test(.timeLimit(.minutes(1))) func cellularStillRetriesAfterWiFiNilAndDistinctFilesStaySeparate() async throws {
        let motion = MotionArtwork(directory: folder, storefront: "us")
        let stillURL = try #require(URL(string: "https://is1-ssl.mzstatic.com/image/thumb/retry/480x640bb.webp"))
        let fileA = folder.appending(path: "a-tall.jpg")
        let fileB = folder.appending(path: "b-tall.jpg")
        let sample = try sampleStill()

        // Cellular caller joins Wi-Fi fetch and retries on cellular when Wi-Fi returns nil
        let (wifiStarted, markWifiStarted) = AsyncStream<Void>.makeStream()
        let (releaseWifi, openWifi) = AsyncStream<Void>.makeStream()
        let modes = Mutex<[Bool]>([])
        let wifi = Task {
            await motion.fetchStill(stillURL, to: fileA, cellular: false) { _, _, _, allowCellular in
                modes.withLock { $0.append(allowCellular) }
                markWifiStarted.yield()
                for await _ in releaseWifi { break }
                return nil
            }
        }
        for await _ in wifiStarted { break }
        let cellular = Task {
            await motion.fetchStill(stillURL, to: fileA, cellular: true) { _, _, _, allowCellular in
                modes.withLock { $0.append(allowCellular) }
                return sample
            }
        }
        try await waitFor { await motion.stillDownloads.waiterCount == 2 }
        openWifi.finish()
        #expect(await wifi.value == nil)
        #expect(await cellular.value?.width == 4, "cellular retries after joined Wi-Fi fetch returns nil")
        let attempts = modes.withLock(\.self)
        #expect(attempts == [false, true])

        // Two albums sharing a preview URL still write both destination files
        let writtenFiles = Mutex<[URL]>([])
        let (firstStarted, markFirstStarted) = AsyncStream<Void>.makeStream()
        let (releaseFirst, openFirst) = AsyncStream<Void>.makeStream()
        let firstAlbum = Task {
            await motion.fetchStill(stillURL, to: fileA, cellular: false) { _, file, _, _ in
                writtenFiles.withLock { $0.append(file) }
                markFirstStarted.yield()
                for await _ in releaseFirst { break }
                return sample
            }
        }
        for await _ in firstStarted { break }
        let secondAlbum = await motion.fetchStill(stillURL, to: fileB, cellular: false) { _, file, _, _ in
            writtenFiles.withLock { $0.append(file) }
            return sample
        }
        openFirst.finish()
        let firstImage = await firstAlbum.value
        let written = writtenFiles.withLock(\.self)
        #expect(firstImage?.width == 4 && secondAlbum?.width == 4)
        #expect(Set(written) == [fileA, fileB])
    }
}
