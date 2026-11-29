import Foundation
import YTMCore

/// Downloaded lyrics, a JSON file per song in `Downloads/Lyrics`, empty for a song with none so it isn't asked again
/// Disk work runs in order on one queue, off the main actor
@MainActor final class DownloadedLyrics {
    /// Songs with a file, fetched as the song's pick stood
    private(set) var saved: Set<String> = []
    /// Fetched this launch, so a picked source's empty answer, perhaps a timeout, is asked at most once
    var asked: Set<String> = []
    /// Fetches that threw, tried again after the rest
    var failed: Set<String> = []
    /// A fetch threw, most likely for the network, so the rest wait for downloads to resume
    var halted = false
    /// Fetched only while on screen, as the sites are other people's free services, and set from the first phase
    var onScreen = false
    /// Between songs, as each asks several sites
    var pause = Duration.seconds(10)
    /// One song's at a time, once the audio is done
    var loading: Task<Void, Never>?
    /// Whose fetch is used, so a source picked by hand is honoured
    weak var player: PlayerController?
    private let directory: URL
    private let queue = DispatchQueue(label: "Lily.Downloads.lyrics", qos: .utility)

    init(in downloads: URL) {
        directory = downloads.appending(path: "Lyrics", directoryHint: .isDirectory)
    }

    isolated deinit {
        loading?.cancel()
    }

    /// Nil unless saved, `.some(nil)` for a song saved as having none, and a file gone or unreadable is saved again
    func read(_ id: String) async -> Lyrics?? {
        guard saved.contains(id), let url = file(id) else { return nil }
        let found = await onQueue { () -> Lyrics?? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            guard !data.isEmpty else { return .some(nil) }
            guard let lyrics = try? JSONDecoder().decode(Lyrics.self, from: data) else { return nil }
            return lyrics
        }
        if found == nil {
            saved.remove(id)
            asked.remove(id)
        }
        return found
    }

    /// Never over a copy already saved, which a changed pick removes first
    func save(_ lyrics: Lyrics?, for id: String) {
        guard let url = file(id), saved.insert(id).inserted else { return }
        let directory = directory
        queue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data: Data? = if let lyrics { try? JSONEncoder().encode(lyrics) } else { Data() }
            try? data?.write(to: url, options: .atomic)
        }
    }

    /// Also asked again, should the song be downloaded again or its pick change
    func remove(_ ids: [String]) {
        asked.subtract(ids)
        failed.subtract(ids)
        let urls = ids.filter { saved.remove($0) != nil }.compactMap { file($0) }
        guard !urls.isEmpty else { return }
        queue.async {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Once the index is read, deletes the files of songs no longer downloaded and notes the rest
    func load(keeping ids: Set<String>) async {
        let directory = directory
        saved = await onQueue { () -> Set<String> in
            let files = FileManager.default
            var kept = Set<String>()
            for url in (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] {
                if ids.contains(url.lastPathComponent) { kept.insert(url.lastPathComponent) } else { try? files.removeItem(at: url) }
            }
            return kept
        }
    }

    /// Nil for an ID that isn't a plain file name, as YouTube's always are
    private func file(_ id: String) -> URL? {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        return directory.appending(path: id, directoryHint: .notDirectory)
    }

    /// After the writes already queued, without holding a thread while they finish
    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: work()) }
        }
    }
}

extension Downloads {
    /// As the app comes on screen and leaves it, since downloaded lyrics are fetched only meanwhile
    public func setOnScreen(_ onScreen: Bool) {
        lyrics.onScreen = onScreen
        if !onScreen { lyrics.loading?.cancel() }
    }

    /// Fetches one song's lyrics then the next, only while no audio downloads so they never take a download's place
    /// `reconcile` calls it on a network downloads may use
    func fetchLyrics() {
        guard lyrics.onScreen, !lyrics.halted, progress.isEmpty, lyrics.loading == nil, !music.lyricsHeld(since: .now), let player = lyrics.player
        else { return }
        let pending = index.songs.keys.filter { !lyrics.saved.contains($0) && !lyrics.asked.contains($0) }
        // Those that threw go last, so one YouTube always refuses holds up no other
        guard let id = pending.first(where: { !lyrics.failed.contains($0) }) ?? pending.first, let song = index.songs[id]?.track else { return }
        // Those the player holds, as for a song downloaded while it played, need no request
        if let held = player.lyricsCache[id] {
            lyrics.asked.insert(id)
            keepLyrics(held, for: id)
            return fetchLyrics()
        }
        let (picked, fetch) = player.lyricsFetch(for: song)
        lyrics.loading = Task { [weak self] in
            let result = await Result { try await fetch() }
            guard let self else { return }
            if !Task.isCancelled {
                switch result {
                case .success(let found) where found.provisional:
                    // Only what the sites not on hold had, so asked again once downloads resume
                    lyrics.halted = true
                case .success(let found):
                    // A pick changed meanwhile is asked again
                    guard lyrics.player?.lyricsPicks[id].source == picked else { break }
                    lyrics.asked.insert(id)
                    if found.lyrics != nil || picked == nil { keepLyrics(found.lyrics, for: id) }
                case .failure:
                    lyrics.failed.insert(id)
                    lyrics.halted = true
                }
                try? await Task.sleep(for: lyrics.pause)
            }
            lyrics.loading = nil
            reconcile()
        }
    }

    /// Saves a downloaded song's lyrics as its pick stands, the rest stay in the player's cache alone
    func keepLyrics(_ found: Lyrics?, for id: String) {
        if index.songs[id] != nil { lyrics.save(found, for: id) }
    }
}
