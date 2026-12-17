import Foundation
import Testing
@testable import YTMAudio

struct TrackAnalysisTests {
    private let megabyte = StreamLoader.rangeLength

    @Test(arguments: [96_000, 384_001], [true, false])
    func rejectsCachedTailsOutsideTheFilesTrimWindow(end: Int64, models: Bool) async throws {
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 384_000))]
        let playback = OfflinePlayback(files: files)
        var cached = AutomixAnalyses()
        cached.tail = .init(end: end, analysis: analysed(stereo(1) { _ in 0.2 }))
        cached.mark(.tail, modelled: true)
        let item = try PlaybackEngineTests.fixture("one", in: files, analyses: cached)
        playback.engine.send { $0.play(item, from: 0, paused: true, session: 1) }
        await playback.state { $0.producing?.download }?.value
        let repaired = await playback.state { engine -> AutomixAnalyses? in
            guard let track = engine.producing else { return nil }
            let limit = PlaybackEngine.trimFrames(Fixtures.rate)
            if models {
                #expect(track.models(for: .tail, tracker: true, reader: nil).beats)
                #expect(track.analyses.tail == nil && !track.analyses.predicted(.tail))
            }
            let tail = track.tail(limit: limit, frames: 144_000, modelling: false, music: nil)
            #expect(tail?.end == 384_000 && tail?.analysis.frames == 336_000)
            return track.analyses
        }
        let result = try #require(repaired)
        #expect(!result.predicted(.tail))
        #expect(result.merged(with: cached) == result)
    }

    @Test func aVocalUpgradeRebuildsAnIncorrectEndInsideTheTrimWindow() async throws {
        let files = ["one": try Fixtures.opusWebM(Fixtures.signal(frames: 384_000))]
        let playback = OfflinePlayback(files: files)
        var cached = AutomixAnalyses()
        cached.tail = .init(end: 336_000, analysis: analysed(stereo(6) { _ in 0.2 }))
        cached.mark(.tail, modelled: true)
        let item = try PlaybackEngineTests.fixture("one", in: files, analyses: cached)
        playback.engine.send { $0.play(item, from: 0, paused: true, session: 1) }
        await playback.state { $0.producing?.download }?.value
        await playback.state { engine in
            guard let track = engine.producing else {
                Issue.record("Missing decoded track")
                return
            }
            let limit = PlaybackEngine.trimFrames(Fixtures.rate)
            _ = track.tail(limit: limit, frames: 144_000, modelling: false, music: .singing)
            #expect(track.beatAsks[.tail]?.meter != nil)
            track.heardMusic(.tail, reading: nil)
            let restored = track.tail(limit: limit, frames: 144_000, modelling: false, music: nil)
            #expect(restored?.end == 384_000 && restored?.analysis.frames == 336_000)
            #expect(!track.analyses.predicted(.tail))
        }
    }

    @Test func aVocalUpgradeBackfillsMissingEnergyAndKeepsTheCachedBeat() async throws {
        let (file, _) = try Fixtures.lossless(frames: 60_000, bits: 16, rate: 44_100)
        let playback = OfflinePlayback(files: ["one": file])
        let item = try AudioItem.fixture("one", length: file.count)
        playback.engine.send { $0.play(item, from: 0, paused: true, session: 1) }
        await playback.state { $0.producing?.download }?.value
        let cues = try #require(MusicCues(seconds: 1, vocals: [0.2..<0.8], bass: [], drums: [], phrases: [], detail: .singing))
        await playback.state { engine in
            guard let track = engine.producing,
                  let tail = track.tail(limit: 0, frames: 44_100, modelling: false, music: nil) else {
                Issue.record("Missing decoded tail")
                return
            }
            var old = tail.analysis
            old.energy = nil
            old.beats = .init(period: 22_050, first: 0, downbeat: 0, source: .beatThis)
            track.analyses.tail = .init(end: tail.end, analysis: old)
            track.analyses.mark(.tail, modelled: true)
            _ = track.tail(limit: 0, frames: 44_100, modelling: false, music: .singing)
            let pending = track.tail(limit: 0, frames: 44_100, modelling: false, music: nil)?.analysis
            #expect(tail.analysis.hasEnergy && pending?.energy == tail.analysis.energy)
            #expect(track.beatAsks[.tail]?.mel == nil && track.beatAsks[.tail]?.tone == nil)
            track.heardMusic(.tail, reading: MusicReading(cues: cues, seed: nil))
            let upgraded = track.analyses.tail?.analysis
            #expect(upgraded?.energy == tail.analysis.energy && upgraded?.cues == cues)
            #expect(upgraded?.beats == old.beats && track.analyses.predicted(.tail))
            _ = track.tail(limit: 0, frames: 44_100, modelling: false, music: .instruments)
            #expect(track.beatAsks[.tail]?.meter == nil && track.beatAsks[.tail]?.samples != nil)
        }
    }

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
        track = Track(item: item, loader: loader, startAt: 0, announcesStart: false)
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
    func intro(frames: Int64) -> Bool { track.intro(frames: frames, modelling: false, music: nil) != nil }
    func tail(limit: Int64, frames: Int64) -> Int64? { track.tail(limit: limit, frames: frames, modelling: false, music: nil)?.end }

    func cancel() async {
        let task = track.download
        track.cancel()
        await task?.value
        try? FileManager.default.removeItem(at: directory)
    }
}
