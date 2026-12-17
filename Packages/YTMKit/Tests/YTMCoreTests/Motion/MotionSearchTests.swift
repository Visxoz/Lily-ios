import CoreGraphics
import Foundation
import Testing
@testable import YTMCore

@Suite(.timeLimit(.minutes(1))) struct MotionSearchTests {
    private let motion = MotionArtwork(directory: URL.temporaryDirectory.appending(path: UUID().uuidString), storefront: "us")
    private let cover = MotionCover(video: URL.temporaryDirectory.appending(path: "album.mp4"), still: nil)

    private func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()), ContinuousClock.now < deadline { await Task.yield() }
        try #require(await condition())
    }

    @Test func skippingTheSongStopsTheLastSearchWithoutCachingAMiss() async {
        let (started, start) = AsyncStream<Void>.makeStream()
        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        let (stopped, stop) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let query = Task { [motion] in
            await motion.lookup("song") {
                start.finish()
                for await _ in blocked {}
                #expect(Task.isCancelled)
                stop.finish()
                // A late answer from a cancelled search mustn't hide the next result
                return [:]
            }
        }
        for await _ in started {}
        query.cancel()
        #expect(await query.value == nil)
        for await _ in stopped {}
        let found = await motion.lookup("song") { [cover] in [.tall: cover] }
        #expect(found?[.tall]?.video == cover.video)
        #expect(!(await motion.isMissed("song")))
    }

    @Test func leavingNowPlayingDoesntStopTheLockScreensSearch() async throws {
        let (started, start) = AsyncStream<Void>.makeStream()
        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let app = Task { [motion, cover] in
            await motion.lookup("album") {
                start.finish()
                for await _ in blocked {}
                #expect(!Task.isCancelled)
                return [.square: cover]
            }
        }
        for await _ in started {}
        let lockScreen = Task { [motion] in
            await motion.lookup("album") {
                Issue.record("Both screens should share the album search")
                return nil
            }
        }
        try await waitFor { await motion.searches.waiterCount == 2 }
        app.cancel()
        #expect(await app.value == nil)
        #expect(await motion.searches.waiterCount == 1)
        unblock.finish()
        #expect(await lockScreen.value?[.square]?.video == cover.video)
        #expect(await motion.searches.waiterCount == 0)
    }

    @Test(arguments: [false, true])
    func wifiOnlyDoesntWaitForACellularRequest(lateMiss: Bool) async {
        let (started, start) = AsyncStream<Void>.makeStream()
        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let cellular = Task { [motion] in
            await motion.lookup("album", cellular: true) {
                start.finish()
                for await _ in blocked {}
                return lateMiss ? [:] : nil
            }
        }
        for await _ in started {}
        let found = await motion.lookup("album", cellular: false) { [cover] in [.square: cover] }
        unblock.finish()
        let late = await cellular.value
        if lateMiss {
            #expect(late?[.square]?.video == cover.video)
        } else {
            #expect(late == nil)
        }
        #expect(found?[.square]?.video == cover.video)
        let cached = await motion.lookup("album", cellular: true) { nil }
        #expect(cached?[.square]?.video == cover.video)
        #expect(!(await motion.isMissed("album")))
    }

    @Test func aLateTidalMissKeepsTheCoverAnotherSongFound() async {
        let (started, start) = AsyncStream<Void>.makeStream()
        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let first = Task { [motion] in
            await motion.lookupTidal(track: "a", album: "album", cellular: false) {
                start.finish()
                for await _ in blocked {}
                return ([:], true)
            }
        }
        for await _ in started {}
        let found = await motion.lookupTidal(track: "b", album: "album", cellular: false) { [cover] in
            ([.square: cover], true)
        }
        unblock.finish()
        #expect(found?[.square]?.video == cover.video)
        #expect(await first.value?[.square]?.video == cover.video)
        #expect(!(await motion.isMissed("tidal album")))
        let cached = await motion.lookupTidal(track: "c", album: "album", cellular: false) {
            Issue.record("The album already has a cover")
            return nil
        }
        #expect(cached?[.square]?.video == cover.video)
    }

    @Test func tidalOnlySharesAnAlbumMissOnceTheAlbumWasMatched() async {
        let missed = await motion.lookupTidal(track: "a", album: "album", cellular: false) { ([:], false) }
        #expect(missed?.isEmpty == true)
        #expect(await motion.isMissed("tidal a"))
        #expect(!(await motion.isMissed("tidal album")))
        let matched = await motion.lookupTidal(track: "b", album: "album", cellular: false) { ([:], true) }
        #expect(matched?.isEmpty == true)
        #expect(await motion.isMissed("tidal album"))
        #expect(!(await motion.isMissed("tidal b")))
    }

    @Test func changingSpotifyAccountCancelsOnlyItsSearches() async throws {
        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let album = Task { [motion, cover] in
            await motion.lookup("album") {
                for await _ in blocked {}
                return [.square: cover]
            }
        }
        let old = Task { [motion] in
            await motion.lookup("spotify track") {
                try? await Task.sleep(for: .seconds(30))
                return [:]
            }
        }
        try await waitFor { await motion.searches.waiterCount == 2 }
        await motion.forgetCanvases()
        #expect(await old.value == nil)
        #expect(await motion.searches.waiterCount == 1)
        let current = await motion.lookup("spotify track") { [cover] in [.tall: cover] }
        #expect(current?[.tall]?.video == cover.video)
        unblock.finish()
        #expect(await album.value?[.square]?.video == cover.video)
        #expect(!(await motion.isMissed("spotify track")))
    }

    @Test func aLateCanvasCantReplaceAClipAfterSignOut() async throws {
        let directory = await motion.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "canvas.mp4")
        let incoming = directory.appending(path: "old.mp4")
        try Data([1]).write(to: incoming)
        let task = Task<URL?, Never> { file }
        await motion.stageDownload(task, for: file, canvas: true)
        await motion.forgetCanvases()
        try Data([2]).write(to: file)
        await #expect(throws: CancellationError.self) { try await motion.install(incoming, at: file, id: 0) }
        #expect(try Data(contentsOf: file) == Data([2]))
    }

    @Test func repeatedClipChecksKeepTheTrimOrderAndNoticeEviction() async throws {
        let directory = await motion.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = try await KeptMotionFixture(in: motion)
        let source = files.source
        let file = files.clip
        let path = file.path(percentEncoded: false)
        let modified = KeptMotionFixture.modified
        #expect(await motion.kept(source) == file)
        let first = try modified(file)
        #expect(await motion.video(source, cellular: false) == file)
        #expect(try modified(file) == first)

        // A concurrent save can make a different file newer at any time
        await motion.beginWrite()
        let old = Date(timeIntervalSince1970: 100)
        for _ in 0..<2 {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
            #expect(await motion.kept(source) == file)
            #expect(try modified(file) > old)
        }
        await motion.endWrite()

        #expect(await motion.kept(source) == file)
        try FileManager.default.removeItem(at: file)
        #expect(await motion.kept(source) == nil)
        try Data(count: 256).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        #expect(await motion.kept(source) == file)
        #expect(try modified(file) > old)
    }

    @Test func aClipAndItsStillShareOneDateUntilTheDatedFileGoes() async throws {
        let directory = await motion.directory
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let pair = try await KeptMotionFixture(in: motion)
        let old = Date(timeIntervalSince1970: 100)
        let modified = KeptMotionFixture.modified
        for file in [pair.clip, pair.still] {
            try files.setAttributes([.modificationDate: old], ofItemAtPath: file.path(percentEncoded: false))
        }
        #expect(await motion.kept(pair.source) == pair.clip)
        let first = try modified(pair.clip)
        #expect(first > old)
        #expect(await motion.still(pair.source, fetching: false, cellular: false) != nil)
        #expect(await motion.kept(pair.source) == pair.clip)
        #expect(try modified(pair.still) == old)
        #expect(try modified(pair.clip) == first)

        try files.removeItem(at: pair.clip)
        #expect(await motion.still(pair.source, fetching: false, cellular: false) != nil)
        #expect(try modified(pair.still) > old)
        #expect(await motion.kept(pair.source) == nil)

        // The remaining still keeps its place ahead of a cover dated between the two reads
        let other = directory.appending(path: "other.mp4")
        let newest = directory.appending(path: "new.mp4")
        let bytes = try Data(contentsOf: pair.still)
        for file in [other, newest] { try bytes.write(to: file) }
        try files.setAttributes([.modificationDate: old.addingTimeInterval(10)], ofItemAtPath: other.path(percentEncoded: false))
        MotionArtwork.trim(directory, keeping: newest, limit: 2 * bytes.count)
        #expect(!files.fileExists(atPath: other.path(percentEncoded: false)))
        #expect(files.fileExists(atPath: pair.still.path(percentEncoded: false)))
    }

    @Test func theNextSongOnAnAlbumRetiresTheDownloadTimer() async throws {
        let file = cover.video
        let (blocked, unblock) = AsyncStream<Void>.makeStream()
        defer { unblock.finish() }
        let task = Task<URL?, Never> {
            for await _ in blocked {}
            return file
        }
        await motion.stageDownload(task, for: file)
        let share: @Sendable () async -> URL? = { [motion, cover] in
            await motion.share(file, from: cover, shape: .tall, canvas: false, cellular: false)
        }
        let first = Task { await share() }
        try await waitFor { await motion.downloads[file]?.waiters == 1 }
        first.cancel()
        try await waitFor { await motion.downloads[file]?.linger != nil }
        let timer = try #require(await motion.downloads[file]?.linger)
        let next = Task { await share() }
        try await waitFor { await motion.downloads[file]?.waiters == 1 }
        #expect(timer.isCancelled)
        #expect(!task.isCancelled)
        unblock.finish()
        #expect(await next.value == file)
        _ = await first.value
    }
}

private extension MotionArtwork {
    func stageDownload(_ task: Task<URL?, Never>, for file: URL, canvas: Bool = false) {
        downloads[file] = Download(id: 0, task: task, cellular: false, canvas: canvas, waiters: 0)
    }
}

/// The Lock Screen asks for the local clip and its first frame in turn
private struct KeptMotionFixture {
    let source: MotionSource
    let clip: URL
    let still: URL

    init(in motion: MotionArtwork) async throws {
        let directory = await motion.directory
        let track = Track(id: "t", title: "Song", album: AlbumRef(id: "MPREb_album", name: "Album"))
        let source = try #require(await motion.source(.square, for: track, fetching: false, cellular: false))
        self.source = source
        clip = directory.appending(path: source.name + ".mp4")
        still = directory.appending(path: source.name + ".jpg")
        try Data(count: 256).write(to: clip)
        let pixels = try #require(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try #require(pixels.makeImage())
        let jpeg = try #require(ImagePipeline.jpeg(image))
        try jpeg.write(to: still)
    }

    static func modified(_ file: URL) throws -> Date {
        let values = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
        return try #require(values[.modificationDate] as? Date)
    }
}
