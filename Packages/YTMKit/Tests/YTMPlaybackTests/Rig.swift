import Foundation
import Network
import Synchronization
import Testing
import YTMAudio
@testable import YTMCore
@testable import YTMPlayback

/// Notes an observed change, for `withObservationTracking`'s `onChange`.
final class ObservedChange: Sendable {
    private let changed = Mutex(false)

    var happened: Bool { changed.withLock { $0 } }

    func mark() {
        changed.withLock { $0 = true }
    }
}

/// Some lookups run past settle(), especially when they're waiting on disk.
nonisolated(nonsending) func waitFor(_ ready: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await ready()) {
        try #require(ContinuousClock.now < deadline, "Timed out waiting for the player", sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Removes a temporary test folder once the owning `Rig` goes away
private final class TempFolder: Sendable {
    let url: URL

    init() {
        url = URL.temporaryDirectory.appending(path: "ytm-tests-\(UUID().uuidString)")
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

extension Queue {
    var recommendedIndices: [Int] { entries.indices.filter { entries[$0].isRecommended } }
    var queuedIndices: [Int] { entries.indices.filter { entries[$0].isQueued } }
}

@MainActor struct Rig {
    let music = FakeMusic()
    let audio = FakeAudio()
    /// Two, as Last.fm and ListenBrainz.
    let scrobblers = [FakeScrobbler(), FakeScrobbler()]
    private let tempFolder: TempFolder
    let store: FileStore
    let settings: SettingsStore
    let history: LocalHistory
    let player: PlayerController

    init(store: FileStore? = nil) {
        let folder = TempFolder()
        tempFolder = folder
        let resolvedStore = store ?? FileStore(directory: folder.url)
        self.store = resolvedStore
        settings = SettingsStore(store: resolvedStore)
        history = LocalHistory(store: resolvedStore)
        player = PlayerController(
            music: music, settings: settings, history: history, scrobbling: scrobblers, lastFM: scrobblers[0], audio: audio, store: resolvedStore, system: false
        )
        // No pauses, settle waits or live network monitor in tests unless a test explicitly sets one
        player.downloads.watchesNetwork = false
        player.downloads.lyrics.pause = .zero
        player.afterStartDelay = .zero
        player.prefetchDelay = .zero
        player.guessDelay = .zero
        player.markersDelay = .zero
        player.recorder.nowPlayingDelay = .zero
        player.listenDelay = .zero
    }

    /// Playing on a device that never answers
    func cast(at position: Double) {
        let connection = NWConnection(host: .ipv4(.loopback), port: 8009, using: .tcp)
        var link = CastLink(session: CastSession(connection, rejoining: nil))
        link.hold(at: position, .playing)
        player.castLink = link
    }

    private var trackedTasks: [Task<Void, Never>?] {
        [
            player.resolving,
            player.afterStart,
            player.prefetchPending?.task,
            player.guessing,
            player.versionLookup,
            player.queueing,
            player.extending,
            player.autoplay,
            player.pendingPlay,
            player.continuing,
        ]
    }

    /// Lets the tasks the player started run as far as they can, waiting on none.
    func yieldToTasks() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Lets the tasks the player started run to their end.
    func settle() async {
        // A task may start another, so this goes round until there was nothing new to wait for
        var awaited = [Task<Void, Never>?](repeating: nil, count: trackedTasks.count)
        for _ in 0..<8 {
            await yieldToTasks()
            var waited = false
            for (index, task) in trackedTasks.enumerated() {
                guard let task, task != awaited[index] else { continue }
                awaited[index] = task
                await task.value
                waited = true
            }
            if !waited { return }
        }
    }

    /// Waits for the launch task to release downloads, recording an issue if it never does.
    func untilReleased() async {
        for attempt in 0..<200 {
            guard player.downloads.held else { return }
            if attempt < 20 {
                await Task.yield()
            } else {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        Issue.record("downloads stayed held after launch")
    }

    /// `ids` whole in the play cache, as the engine keeps them, nil asked as kept before that was recorded
    func cache(_ ids: String..., asked: StreamAsk? = nil) throws {
        for id in ids {
            var stream = FakeMusic.stream(id)
            stream.asked = asked
            audio.cached["\(id)-251"] = try JSONEncoder().encode(stream)
        }
    }

    var playing: AudioItem? { audio.played.last?.item }

    /// Plays the item the engine was last given until its first sound.
    func soundStarts() async {
        guard let id = playing?.id else { return }
        player.handle(.started(id: id))
        await settle()
    }

    /// Plays what the engine is given until its first sound, waiting on no task as a radio may be held back
    func soundStartsUnsettled() async {
        await yieldToTasks()
        if let id = playing?.id { player.handle(.started(id: id)) }
        await yieldToTasks()
    }

    /// Plays until the first sound
    @discardableResult func play(_ tracks: [Track], startAt index: Int? = nil) async -> Rig {
        player.play(tracks, startAt: index)
        await settle()
        await soundStarts()
        return self
    }

    func tick(through seconds: ClosedRange<Int>) {
        for second in seconds {
            audio.currentTime = Double(second)
            player.onTick()
        }
    }

    func tick(at seconds: Double) async {
        audio.currentTime = seconds
        player.onTick()
        await settle()
    }
}

/// Where a play sends its watch time
func watchTime(scheduled: [Int] = [10, 20, 30]) throws -> WatchTime {
    WatchTime(url: try #require(URL(string: "https://s.youtube.com/api/stats/watchtime")), scheduled: scheduled, every: 40, login: nil)
}

/// A store whose `file` holds `value` but can't be read, as on a locked phone, until `unlock`
func lockedStore<Value: Codable & Sendable>(_ value: Value, in file: StoreFile) throws -> (FileStore, unlock: () throws -> Void) {
    let directory = URL.temporaryDirectory.appending(path: "ytm-locked-\(UUID().uuidString)")
    let store = FileStore(directory: directory)
    store.save(value, to: file)
    #expect(store.load(Value.self, from: file) != nil)
    let path = directory.appending(path: file.rawValue + ".json").path(percentEncoded: false)
    let permissions = { (mode: Int) in try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path) }
    try permissions(0)
    return (store, { try permissions(0o644) })
}

/// Polls for what a timer or another task brings about, rather than guess how long a busy machine takes
nonisolated(nonsending) func until(_ ready: () async -> Bool) async {
    for _ in 0..<2_000 {
        if await ready() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
}

@MainActor func started(_ rig: Rig = Rig()) async -> Rig {
    await rig.player.start()
    // The launch task (`warmUp` and `downloads.release`) finishes before tests touch downloads
    await rig.untilReleased()
    rig.player.downloads.follow(online: true, metered: false)
    return rig
}
