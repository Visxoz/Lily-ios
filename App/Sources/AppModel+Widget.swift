import CryptoKit
import Foundation
import WidgetKit
import YTMCore

extension AppModel {
    /// Keeps the widget on the playing song and its play state, for the app's life
    func feedWidget() async {
        var shown: NowPlayingSnapshot?
        var generation = 0
        for await (track, playing) in Observations({ (self.player.current, self.player.isPlaying) }) {
            let song = track.map {
                NowPlayingSnapshot(title: $0.title, artist: $0.artistNames, isPlaying: playing, artwork: $0.thumbnail.map(WidgetFeed.artworkName))
            }
            // The first always, so a song the last run left is cleared
            guard generation == 0 || song != shown else { continue }
            shown = song
            generation += 1
            Task { [generation, url = track?.thumbnail] in await WidgetFeed.shared.show(song, artwork: url, generation: generation) }
        }
    }
}

/// Writes the widget's files off the main actor, dropping a write a newer one has overtaken
private actor WidgetFeed {
    static let shared = WidgetFeed()
    /// A square as both sizes fill, as sharp as a small widget is wide and well within what WidgetKit will draw
    private static let artworkEdge = 512
    private var latest = 0

    nonisolated static func artworkName(_ url: String) -> String {
        "Artwork-\(SHA256.hash(data: Data(url.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()).jpg"
    }

    func show(_ song: NowPlayingSnapshot?, artwork url: String?, generation: Int) async {
        guard generation > latest, let folder = NowPlayingSnapshot.folder else { return }
        latest = generation
        let file = folder.appending(path: NowPlayingSnapshot.file)
        guard let song else {
            try? FileManager.default.removeItem(at: file)
            return reload()
        }
        guard let name = song.artwork, let url,
              !FileManager.default.fileExists(atPath: folder.appending(path: name).path(percentEncoded: false))
        else { return write(song, to: file) }
        var bare = song
        bare.artwork = nil
        let cached = ImagePipeline.shared.cachedImage(for: url, pixelEdge: ImagePipeline.playerEdge)
        // The text at once unless the artwork is at hand, so a slow fetch never holds the title back
        if cached == nil { write(bare, to: file) }
        let image = if let cached { cached } else { await ImagePipeline.shared.image(for: url, pixelEdge: ImagePipeline.playerEdge) }
        guard generation == latest else { return }
        if let jpeg = image.flatMap({ ImagePipeline.jpeg($0, square: Self.artworkEdge) }), keep(jpeg, named: name, in: folder) {
            write(song, to: file)
        } else if cached != nil {
            write(bare, to: file)
        }
    }

    /// The last song's artwork goes, so only one is ever kept
    private func keep(_ jpeg: Data, named name: String, in folder: URL) -> Bool {
        guard (try? jpeg.write(to: folder.appending(path: name), options: .atomic)) != nil else { return false }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for old in files where old.hasPrefix("Artwork-") && old != name {
            try? FileManager.default.removeItem(at: folder.appending(path: old))
        }
        return true
    }

    private func write(_ song: NowPlayingSnapshot, to file: URL) {
        guard let data = try? JSONEncoder().encode(song), (try? data.write(to: file, options: .atomic)) != nil else { return }
        reload()
    }

    private func reload() {
        WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingSnapshot.kind)
    }
}
