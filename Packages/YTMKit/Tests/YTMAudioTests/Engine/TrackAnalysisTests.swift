import Foundation
import Testing
@testable import YTMAudio

struct TrackAnalysisTests {
    private let megabyte = StreamLoader.rangeLength

    @Test func introDemandsPastUpcomingCapWhenPacketsAreUnindexed() async throws {
        // 30 seconds padded past 1 MiB so upcomingCap stops before 25 s of packets are indexed
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 1_440_000), cues: true, filler: 60_000)
        #expect(Int64(file.count) > megabyte)
        let source = MemoryByteSource(files: ["next": file], piece: 65_536)
        let item = try AudioItem.fixture("next", length: file.count)
        let driver = try TrackDriver(item: item, upcomingCap: StreamLoader.upcomingLimit)
        await driver.start(source: source)
        for _ in 0..<1_000 {
            guard await driver.available() < megabyte else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == megabyte, "upcoming cap holds at 1 MiB before intro analysis")
        #expect(await driver.trimLead(limit: Int64(AudioPlayer.silenceTrimSeconds * Fixtures.rate)))

        let frames = Int64(25 * Fixtures.rate)
        var analysed = false
        for _ in 0..<1_000 {
            if await driver.intro(frames: frames) {
                analysed = true
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(analysed, "intro demanded past upcomingCap and completed")
        #expect(await driver.available() > megabyte)
        await driver.cancel()
    }

    @Test func introDemandsNeededBytesWhenPacketsArePreIndexed() async throws {
        // Plain AAC with moov at the start indexes all packets up front, with media data past 1 MiB
        let (file, _) = try Fixtures.plainAAC(Fixtures.signal(frames: 1_323_000), layout: .init(gap: 3_000))
        #expect(Int64(file.count) > 2 * megabyte)
        let source = MemoryByteSource(files: ["plain": file], piece: 65_536)
        let item = try AudioItem.fixture("plain", length: file.count)
        let driver = try TrackDriver(item: item, upcomingCap: StreamLoader.upcomingLimit)
        await driver.start(source: source)
        for _ in 0..<1_000 {
            guard await driver.available() < megabyte else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == megabyte)
        #expect(await driver.trimLead(limit: Int64(AudioPlayer.silenceTrimSeconds * 44_100)))

        let frames = Int64(20 * 44_100)
        var analysed = false
        for _ in 0..<1_000 {
            if await driver.intro(frames: frames) {
                analysed = true
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(analysed, "intro demanded the packet bytes past upcomingCap and completed")
        #expect(await driver.available() > megabyte)
        await driver.cancel()
    }

    @Test func tailReturnsNilWithoutDemandingOnIncompletePacedTrack() async throws {
        // 10 seconds padded past 2 MiB so a paced loader stops at 512 KiB
        let file = try Fixtures.opusWebM(Fixtures.signal(frames: 480_000), cues: true, filler: 250_000)
        #expect(Int64(file.count) > 2 * megabyte)
        let source = MemoryByteSource(files: ["tail": file], piece: 65_536)
        let item = try AudioItem.fixture("tail", length: file.count)
        let driver = try TrackDriver(item: item, upcomingCap: nil)
        await driver.start(source: source)
        for _ in 0..<1_000 {
            guard await driver.available() < StreamLoader.secondRangeLength else { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await driver.available() == StreamLoader.secondRangeLength, "paced loader holds at 512 KiB")

        let limit = Int64(AudioPlayer.silenceTrimSeconds * Fixtures.rate)
        let frames = Int64(4 * Fixtures.rate)
        #expect(await driver.tail(limit: limit, frames: frames) == nil)
        try await Task.sleep(for: .milliseconds(30))
        let available = await driver.available()
        let complete = await driver.isComplete()
        #expect(available == StreamLoader.secondRangeLength && !complete, "tail never wakes an incomplete paced loader")
        await driver.cancel()
    }
}

private actor TrackDriver {
    private let directory: URL
    private let cache: AudioCache
    private let track: Track

    init(item: AudioItem, upcomingCap: Int64?) throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        cache = AudioCache(.init(directory: directory, limit: 16 << 20))
        let loader = try StreamLoader(item: item, cache: cache, paced: true)
        loader.setUpcomingCap(upcomingCap)
        track = Track(item: item, loader: loader, startAt: 0, announcesStart: false, modelling: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    func start(source: any ByteSource) {
        track.download = Task { [self] in
            _ = await track.loader.run(source: source) { data in
                guard !track.isCancelled else { return }
                track.receive(data)
            }
        }
    }

    func available() -> Int64 { track.loader.available }
    func isComplete() -> Bool { track.loader.isComplete }
    func trimLead(limit: Int64) -> Bool { track.trimLeadingSilence(limit: limit) }
    func intro(frames: Int64) -> Bool { track.intro(frames: frames, modelling: false) != nil }
    func tail(limit: Int64, frames: Int64) -> Int64? { track.tail(limit: limit, frames: frames, modelling: false)?.end }

    func cancel() async {
        let task = track.download
        track.cancel()
        await task?.value
        try? FileManager.default.removeItem(at: directory)
    }
}
