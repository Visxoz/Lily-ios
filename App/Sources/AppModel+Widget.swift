import CoreGraphics
import CryptoKit
import Foundation
import WidgetKit
import YTMCore

extension AppModel {
    /// Keeps the widget on the playing song, its play state and place, for the app's life
    func feedWidget() async {
        showInWidget()
        let changes = Observations {
            let player = self.player
            // Presentations so a song shown again, as on repeat, starts its bar again
            return (
                player.current, player.presentations, player.isPlaying, player.isBuffering, player.duration, player.lastSeek,
                player.playbackSpeed, player.isPlayingStorySoundtrack
            )
        }
        var lastPlaying = player.isPlaying
        var wasStory = player.isPlayingStorySoundtrack
        defer { widgetDebounce.take()?.cancel() }
        for await _ in changes {
            let story = player.isPlayingStorySoundtrack
            if story {
                wasStory = true
                widgetDebounce.take()?.cancel()
                continue
            }
            let playing = player.isPlaying
            // Flush play/pause flips, story exit and empty queue immediately, coalesce skip and buffering bursts to protect WidgetKit budget
            if wasStory || playing != lastPlaying || player.current == nil {
                wasStory = false
                lastPlaying = playing
                showInWidget()
            } else {
                widgetDebounce?.cancel()
                let delay: Duration = playing && player.isBuffering ? .milliseconds(800) : .milliseconds(200)
                widgetDebounce = Task { [weak self] in
                    try? await Task.sleep(for: delay, tolerance: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    self?.showInWidget()
                }
            }
        }
    }

    /// Current playback time in seconds, holding a recent seek briefly until the engine's clock catches up
    func currentPlaybackTime() -> Double {
        let time = player.currentTime
        let hold = seekHold(at: time)
        (widgetSeek, widgetSeeks, widgetSong) = (hold.held, hold.seeks, hold.song)
        return hold.held?.to ?? time
    }

    /// Playback time without mutating seek tracking, for previews that only read it
    func peekPlaybackTime() -> Double {
        let time = player.currentTime
        return seekHold(at: time).held?.to ?? time
    }

    /// The seek still held over `time`, with the seek count and song it was judged against
    private func seekHold(at time: Double) -> (held: (to: Double, at: ContinuousClock.Instant)?, seeks: Int, song: Int) {
        let (seek, shown) = (player.lastSeek, player.presentations)
        var held = widgetSeek
        // A new song's place is held until it sounds, and a seek seen with it may be the last one's
        if shown != widgetSong { held = nil } else if seek.count != widgetSeeks { held = (seek.to, .now) }
        // The engine seeks on its own queue, so its clock may lag a moment
        if let pending = held, abs(time - pending.to) < 0.5 || ContinuousClock.now - pending.at > .seconds(1) { held = nil }
        return (held, seek.count, shown)
    }

    /// Refreshes whether any Now Playing widget is installed after returning to the foreground
    func refreshWidgetConfiguration() async {
        await WidgetFeed.shared.refreshWidgets()
    }

    /// Writes the player's state for the widget, returning the write unless nothing changed
    @discardableResult func showInWidget() -> Task<Void, Never>? {
        guard !player.isPlayingStorySoundtrack else { return nil }
        widgetDebounce.take()?.cancel()
        let elapsed = currentPlaybackTime()
        let (playing, length) = (player.isPlaying, player.duration)
        let fetchArtwork = playing && !player.isBuffering
        let song = player.current.map {
            NowPlayingSnapshot(
                title: $0.title, artist: $0.artistNames, isPlaying: playing, artwork: $0.thumbnail.map(WidgetFeed.artworkName),
                timing: .init(
                    elapsed: elapsed, length: length, total: Formatting.duration(Int(length)), speed: player.playbackSpeed,
                    running: playing && !player.isBuffering
                )
            )
        }
        // The first always, so a song the last run left is cleared, and again once sound starts so deferred art can fetch
        guard widgetWrites == 0 || song != widgetShown || (fetchArtwork && !widgetArtworkAllowed) else { return nil }
        widgetShown = song
        widgetArtworkAllowed = fetchArtwork
        widgetWrites += 1
        return Task { [generation = widgetWrites, url = player.current?.thumbnail] in
            await WidgetFeed.shared.show(song, artwork: url, fetchArtwork: fetchArtwork, generation: generation)
        }
    }
}

/// Writes the widget's files off the main actor, dropping a write a newer one has overtaken
private actor WidgetFeed {
    static let shared = WidgetFeed()
    /// As sharp as the medium one's artwork is tall, and well within what WidgetKit will draw
    private static let artworkEdge = 512
    private let encoder = JSONEncoder()
    private var latest = 0
    /// The newest song, written again once its artwork lands
    private var shown: NowPlayingSnapshot?
    private var shownURL: String?
    private var shownFetchArtwork = false
    /// Only a yes is kept, until the next foreground, as a first widget can be added while Lily plays in the background
    private var hasWidgets: Bool?
    private var widgetGeneration: UInt64 = 0
    private var widgetCheck: (generation: UInt64, task: Task<Bool, Never>)?
    /// One fetch, for the artwork the newest song wants
    private var fetch: (name: String, task: Task<Void, Never>)?
    /// What the play control last showed, nil so a run's first write sets it, as a run cut short leaves it playing
    private var controlPlaying: Bool?
    /// Tracks the written artwork filename so subsequent swaps unlink in O(1) without scanning the folder
    private var lastArtworkName: String?
    private var sweptOldArtwork = false
    /// Whether `shown` has been written for an installed widget, false when skipped while no widget was present
    private var writtenForWidgets = false

    private nonisolated static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    nonisolated static func artworkName(_ url: String) -> String {
        var hasher = SHA256()
        var copy = url
        copy.withUTF8 { hasher.update(bufferPointer: UnsafeRawBufferPointer($0)) }
        let digest = hasher.finalize()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        for byte in digest.prefix(8) {
            bytes.append(hexDigits[Int(byte >> 4)])
            bytes.append(hexDigits[Int(byte & 0x0f)])
        }
        return "Artwork-\(String(decoding: bytes, as: UTF8.self)).jpg"
    }

    func refreshWidgets() async {
        widgetGeneration &+= 1
        hasWidgets = nil
        widgetCheck = nil
        guard await widgetsInstalled(), let song = shown, let folder = NowPlayingSnapshot.folder else { return }
        let file = folder.appending(path: NowPlayingSnapshot.file)
        // Heal a snapshot skipped while no widget was installed, even when artwork is nil or already on disk
        if !writtenForWidgets {
            publishForWidget(song, url: shownURL, in: folder, file: file)
            return
        }
        guard let url = shownURL, let name = song.artwork,
              !FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false)),
              fetch == nil
        else { return }
        if let cached = ImagePipeline.shared.cachedImage(for: url, pixelEdge: ImagePipeline.playerEdge) {
            adopt(cached, for: song, named: name, in: folder, file: file)
            return
        }
        startArtworkLoad(named: name, url: url, folder: folder, file: file)
    }

    func show(_ song: NowPlayingSnapshot?, artwork url: String?, fetchArtwork: Bool, generation: Int) async {
        guard generation > latest, let folder = NowPlayingSnapshot.folder else { return }
        latest = generation
        shown = song
        shownURL = url
        shownFetchArtwork = fetchArtwork
        if fetch?.name != song?.artwork {
            fetch?.task.cancel()
            fetch = nil
        }
        let installed = await widgetsInstalled()
        guard generation == latest else { return }
        let file = folder.appending(path: NowPlayingSnapshot.file)
        guard let song else {
            writtenForWidgets = installed
            try? FileManager.default.removeItem(at: file)
            return reload(installed: installed)
        }
        if !installed {
            writtenForWidgets = false
            // Without a widget, only Control Centre's PlayPause control reads this file and only for `isPlaying`
            guard song.isPlaying != controlPlaying else { return }
            var bare = song
            bare.artwork = nil
            write(bare, to: file, installed: false)
            return
        }
        publishForWidget(song, url: url, in: folder, file: file)
    }

    private func publishForWidget(_ song: NowPlayingSnapshot, url: String?, in folder: URL, file: URL) {
        writtenForWidgets = true
        guard let name = song.artwork, let url,
              !FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false))
        else {
            write(song, to: file, installed: true)
            return
        }
        var bare = song
        bare.artwork = nil
        if let cached = ImagePipeline.shared.cachedImage(for: url, pixelEdge: ImagePipeline.playerEdge) {
            fetch?.task.cancel()
            fetch = nil
            if !adopt(cached, for: song, named: name, in: folder, file: file) { write(bare, to: file, installed: true) }
            return
        }
        // The text at once and the artwork once read or fetched, so a slow load holds back neither the title nor an intent
        write(bare, to: file, installed: true)
        guard fetch == nil else { return }
        startArtworkLoad(named: name, url: url, folder: folder, file: file)
    }

    private func startArtworkLoad(named name: String, url: String, folder: URL, file: URL) {
        fetch = (name, Task {
            // Check local disk cache first, hitting the wire only once sound starts
            let local = await ImagePipeline.shared.cachedOnDisk(for: url, pixelEdge: ImagePipeline.playerEdge)
            guard !Task.isCancelled else { return }
            let image: CGImage?
            if let local {
                image = local
            } else if shouldFetchFromNetwork(for: name) {
                image = await ImagePipeline.shared.image(for: url, pixelEdge: ImagePipeline.playerEdge)
            } else {
                image = nil
            }
            guard !Task.isCancelled else { return }
            finishArtworkLoad(named: name, image: image, folder: folder, file: file)
        })
    }

    private func shouldFetchFromNetwork(for name: String) -> Bool {
        shown?.artwork == name && shownFetchArtwork
    }

    private func finishArtworkLoad(named name: String, image: CGImage?, folder: URL, file: URL) {
        if fetch?.name == name { fetch = nil }
        guard let image, let shown, shown.artwork == name else { return }
        adopt(image, for: shown, named: name, in: folder, file: file)
    }

    private func widgetsInstalled() async -> Bool {
        if let hasWidgets { return hasWidgets }
        let generation = widgetGeneration
        let task: Task<Bool, Never>
        if let existing = widgetCheck, existing.generation == generation {
            task = existing.task
        } else {
            let started = Task<Bool, Never> {
                await withCheckedContinuation { continuation in
                    WidgetCenter.shared.getCurrentConfigurations { result in
                        switch result {
                        case .success(let infos):
                            continuation.resume(returning: infos.contains { $0.kind == NowPlayingSnapshot.kind })
                        case .failure:
                            // Default safely to true only when WidgetKit cannot report configurations
                            continuation.resume(returning: true)
                        }
                    }
                }
            }
            widgetCheck = (generation, started)
            task = started
        }
        let installed = await task.value
        if widgetGeneration == generation {
            hasWidgets = installed ? true : nil
            if widgetCheck?.generation == generation { widgetCheck = nil }
        }
        return installed
    }

    /// Kept as a JPEG before the song names it, and the last song's goes after, so the widget never finds it missing
    @discardableResult
    private func adopt(_ image: CGImage, for song: NowPlayingSnapshot, named name: String, in folder: URL, file: URL) -> Bool {
        guard let jpeg = ImagePipeline.jpeg(image, square: Self.artworkEdge),
              (try? jpeg.write(to: folder.appending(path: name), options: .atomic)) != nil
        else { return false }
        guard write(song, to: file, installed: true) else { return true }
        if !sweptOldArtwork {
            sweptOldArtwork = true
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
            for old in files where old.hasPrefix("Artwork-") && old != name {
                try? FileManager.default.removeItem(at: folder.appending(path: old))
            }
        } else if let old = lastArtworkName, old != name {
            try? FileManager.default.removeItem(at: folder.appending(path: old))
        }
        lastArtworkName = name
        return true
    }

    @discardableResult
    private func write(_ song: NowPlayingSnapshot, to file: URL, installed: Bool) -> Bool {
        guard let data = try? encoder.encode(song), (try? data.write(to: file, options: .atomic)) != nil else { return false }
        reload(installed: installed)
        return true
    }

    private func reload(installed: Bool) {
        if installed {
            WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingSnapshot.kind)
        }
        let playing = shown?.isPlaying ?? false
        guard playing != controlPlaying else { return }
        controlPlaying = playing
        ControlCenter.shared.reloadControls(ofKind: NowPlayingSnapshot.playPauseKind)
    }
}
