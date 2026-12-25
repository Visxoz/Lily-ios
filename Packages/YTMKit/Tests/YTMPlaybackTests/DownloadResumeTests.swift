import Foundation
import Synchronization
import Testing
@testable import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

/// Goes quiet halfway through a file, until `open`
private final class HalfLink: ByteSource {
    static let half = StreamLoader.rangeLength / 2
    private let state = Mutex<(starts: [Int64], isOpen: Bool, held: [AsyncThrowingStream<Data, any Error>.Continuation])>(([], false, []))

    /// Its request then ends only at `letGo`, even once cancelled
    private let lingering = Mutex<(on: Bool, sent: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, false, nil))

    func linger() { lingering.withLock { $0.on = true } }
    var isLingering: Bool { lingering.withLock { $0.waiting != nil } }
    func letGo() { lingering.withLock { $0.waiting.take() }?.resume() }

    private func lingeringBytes() async -> Data? {
        let first = lingering.withLock { lingering in
            defer { lingering.sent = true }
            return !lingering.sent
        }
        if first { return Data(count: Int(Self.half)) }
        await withCheckedContinuation { waiting in lingering.withLock { $0.waiting = waiting } }
        return nil
    }

    func open() { state.withLock { $0.isOpen = true; $0.starts = [] } }
    /// Since it opened, if it has
    var starts: [Int64] { state.withLock(\.starts) }

    func bytes(
        of url: URL, headers: [String: String], range: Range<Int64>, cheapOnly: Bool, pinned: AudioItem.Pinned?,
        onRedirect: (@Sendable (URL) -> Void)?
    ) -> AsyncThrowingStream<Data, any Error> {
        if lingering.withLock(\.on) { return AsyncThrowingStream(unfolding: { [self] in await lingeringBytes() }) }
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        state.withLock { state in
            state.starts.append(range.lowerBound)
            let stop = state.isOpen ? range.upperBound : min(range.upperBound, Self.half)
            if stop > range.lowerBound { continuation.yield(Data(count: Int(stop - range.lowerBound))) }
            if stop == range.upperBound { continuation.finish() } else { state.held.append(continuation) }
        }
        return stream
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct DownloadResumeTests {
    private let folder: URL
    private let store: FileStore
    private let link = HalfLink()

    init() {
        folder = URL.temporaryDirectory.appending(path: "ytm-resume-\(UUID().uuidString)")
        store = FileStore(directory: folder)
    }

    /// Song "a" half downloaded
    private func halfway() async throws -> (PlayerController, Downloads) {
        let music = FakeMusic()
        music.set { $0.lengths["a"] = StreamLoader.rangeLength }
        let audio = AudioPlayer(
            output: .offline(sampleRate: 48_000), source: link, cache: .init(directory: store.downloads.appending(path: "play"), limit: .max)
        )
        let player = PlayerController(
            music: music, settings: SettingsStore(store: store), history: LocalHistory(store: store), scrobbling: [], lastFM: FakeScrobbler(),
            audio: audio, store: store, system: false
        )
        let downloads = player.downloads
        downloads.watchesNetwork = false
        await player.start()
        await until { !downloads.held }
        downloads.follow(online: true, metered: false)
        downloads.download(song("a"))
        await until { downloads.state(of: "a") == .downloading(0.5) }
        try #require(downloads.state(of: "a") == .downloading(0.5))
        return (player, downloads)
    }

    /// Its part held once this returns
    private func goOffline(_ downloads: Downloads) async {
        downloads.follow(online: false, metered: false)
        await until { await downloads.audio.partIDs == ["a"] }
        #expect(await downloads.audio.partIDs == ["a"])
    }

    private func partFiles(_ downloads: Downloads) -> Int {
        downloads.audio.directory.fileNames().count { $0.hasSuffix(".part") }
    }

    @Test func aDownloadTheNetworkCutShortCarriesOn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (player, downloads) = try await halfway()
        await goOffline(downloads)
        link.open()
        downloads.follow(online: true, metered: false)
        await until { downloads.state(of: "a") == .downloaded }
        #expect(downloads.state(of: "a") == .downloaded)
        #expect(link.starts == [HalfLink.half])
        withExtendedLifetime(player) {}
    }

    @Test(arguments: [true, false]) func aRemovedSongLeavesNoPart(offline: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (player, downloads) = try await halfway()
        if offline {
            await goOffline(downloads)
        }
        downloads.remove(song("a"))
        await until { partFiles(downloads) == 0 }
        #expect(partFiles(downloads) == 0)
        #expect(await downloads.audio.partIDs.isEmpty)
        withExtendedLifetime(player) {}
    }

    /// The removal's own check finds nothing, as the part is held only once the cancelled download ends
    @Test func aPartHeldAfterItsSongWasRemovedGoes() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        link.linger()
        let (player, downloads) = try await halfway()
        await until { link.isLingering }
        try #require(link.isLingering)
        downloads.remove(song("a"))
        for _ in 0..<50 { await Task.yield() }
        #expect(await downloads.audio.partIDs.isEmpty)
        #expect(partFiles(downloads) == 1, "the download hasn't ended yet")
        link.letGo()
        await until { partFiles(downloads) == 0 }
        #expect(partFiles(downloads) == 0)
        withExtendedLifetime(player) {}
    }

    @Test func aSongThatFailsForGoodLeavesNoPart() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let (player, downloads) = try await halfway()
        await goOffline(downloads)
        downloads.failed = ["a": "Not available"]
        downloads.reconcile()
        await until { partFiles(downloads) == 0 }
        #expect(partFiles(downloads) == 0)
        withExtendedLifetime(player) {}
    }
}
