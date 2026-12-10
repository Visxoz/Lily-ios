import CoreGraphics
import CryptoKit
import Foundation
import WidgetKit
import YTMCore

extension AppModel {
    /// Keeps the widget on the playing song, its play state and place, for the app's life
    func feedWidget() async {
        showInWidget()
        prepareLyricActivity()
        let changes = Observations {
            let player = self.player
            // Presentations so a song shown again, as on repeat, starts its bar again
            return (
                player.current, player.presentations, player.isPlaying, player.isBuffering, player.duration, player.lastSeek,
                player.playbackSpeed, player.lyrics, player.lyricsPick, self.settings.value.lyricsOnLockScreen
            )
        }
        for await _ in changes {
            showInWidget()
            showLyricActivity()
        }
    }

    /// Current playback time in seconds, holding a recent seek briefly until the engine's clock catches up
    func currentPlaybackTime() -> Double {
        let seek = player.lastSeek
        let shown = player.presentations
        if shown != widgetSong {
            // A new song's place is held until it sounds, and a seek seen with it may be the last one's
            widgetSeek = nil
        } else if seek.count != widgetSeeks {
            widgetSeek = (seek.to, .now)
        }
        (widgetSeeks, widgetSong) = (seek.count, shown)
        let time = player.currentTime
        // The engine seeks on its own queue, so its clock may lag a moment
        if let pending = widgetSeek, abs(time - pending.to) < 0.5 || ContinuousClock.now - pending.at > .seconds(1) {
            widgetSeek = nil
        }
        return widgetSeek?.to ?? time
    }

    /// Playback time without mutating seek tracking, for previews that only read it
    func peekPlaybackTime() -> Double {
        let time = player.currentTime
        guard player.presentations == widgetSong else { return time }
        if player.lastSeek.count != widgetSeeks {
            let target = player.lastSeek.to
            return abs(time - target) >= 0.5 ? target : time
        }
        if let pending = widgetSeek, abs(time - pending.to) >= 0.5, ContinuousClock.now - pending.at <= .seconds(1) {
            return pending.to
        }
        return time
    }

    /// Refreshes whether any Now Playing widget is installed after returning to the foreground
    func refreshWidgetConfiguration() async {
        await WidgetFeed.shared.refreshWidgets()
    }

    /// Writes the player's state for the widget, returning the write unless nothing changed
    @discardableResult func showInWidget() -> Task<Void, Never>? {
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
    /// Cached per foreground session so users without widgets spend zero wire bytes on widget artwork
    private var hasWidgets: Bool?
    private var widgetGeneration: UInt64 = 0
    private var widgetCheck: (generation: UInt64, task: Task<Bool, Never>)?
    /// One fetch, for the artwork the newest song wants
    private var fetch: (name: String, task: Task<Void, Never>)?
    /// What the play control last showed, nil so a run's first write sets it, as a run cut short leaves it playing
    private var controlPlaying: Bool?

    nonisolated static func artworkName(_ url: String) -> String {
        "Artwork-\(SHA256.hash(data: Data(url.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()).jpg"
    }

    func refreshWidgets() async {
        widgetGeneration &+= 1
        hasWidgets = nil
        widgetCheck = nil
        guard await widgetsInstalled(), let song = shown, let url = shownURL, let name = song.artwork,
              let folder = NowPlayingSnapshot.folder,
              !FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false)),
              fetch == nil
        else { return }
        let file = folder.appending(path: NowPlayingSnapshot.file)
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
        let file = folder.appending(path: NowPlayingSnapshot.file)
        guard let song else {
            try? FileManager.default.removeItem(at: file)
            return reload()
        }
        guard let name = song.artwork, let url,
              !FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false))
        else {
            write(song, to: file)
            return
        }
        var bare = song
        bare.artwork = nil
        let installed = await widgetsInstalled()
        guard generation == latest else { return }
        if !installed {
            write(bare, to: file)
            return
        }
        if let cached = ImagePipeline.shared.cachedImage(for: url, pixelEdge: ImagePipeline.playerEdge) {
            fetch?.task.cancel()
            fetch = nil
            if !adopt(cached, for: song, named: name, in: folder, file: file) { write(bare, to: file) }
            return
        }
        // The text at once and the artwork once read or fetched, so a slow load holds back neither the title nor an intent
        write(bare, to: file)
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
            hasWidgets = installed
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
        guard write(song, to: file) else { return true }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for old in files where old.hasPrefix("Artwork-") && old != name {
            try? FileManager.default.removeItem(at: folder.appending(path: old))
        }
        return true
    }

    @discardableResult
    private func write(_ song: NowPlayingSnapshot, to file: URL) -> Bool {
        guard let data = try? encoder.encode(song), (try? data.write(to: file, options: .atomic)) != nil else { return false }
        reload()
        return true
    }

    private func reload() {
        if hasWidgets != false {
            WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingSnapshot.kind)
        }
        let playing = shown?.isPlaying ?? false
        guard playing != controlPlaying else { return }
        controlPlaying = playing
        ControlCenter.shared.reloadControls(ofKind: NowPlayingSnapshot.playPauseKind)
    }
}
