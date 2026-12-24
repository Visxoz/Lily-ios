import Foundation
import os
import YTMAudio
import YTMCore

/// Downloaded lyrics, a JSON file per song, empty for none so it isn't asked again
/// Disk work runs in order on one queue, off the main actor
@MainActor final class DownloadedLyrics {
    /// Songs with a file, fetched as the song's pick stood
    private(set) var saved: Set<String> = []
    /// Fetched this launch, a picked source's empty answer, perhaps a timeout, retried next launch
    var asked: Set<String> = []
    /// Fetches that threw, tried again after the rest
    var failed: Set<String> = []
    /// A fetch threw, likely the network, so the rest wait for downloads to resume
    var halted = false
    /// Fetched only on screen, as the sites are others' free services
    var onScreen = false
    /// Between songs, as each asks several sites
    var pause = Duration.seconds(10)
    /// One song's at a time, once the audio is done
    var loading: Task<Void, Never>?
    /// Monotonic generation so a cancelled or superseded fetch never clobbers a newer one
    var loadingGeneration: UInt64 = 0
    /// Its fetch honours a source picked by hand
    weak var player: PlayerController?
    private struct LoadChanges {
        var added: Set<String> = []
        var removed: Set<String> = []
    }

    private let directory: URL
    private let queue = DispatchQueue(label: "Lily.Downloads.lyrics", qos: .utility)
    private var activeLoads: [UInt64: LoadChanges] = [:]
    private var nextLoadID: UInt64 = 0

    init(in downloads: URL) {
        directory = downloads.appending(path: "Lyrics", directoryHint: .isDirectory)
    }

    isolated deinit {
        loading?.cancel()
    }

    /// Nil unless saved, `.some(nil)` for none, a lost or unreadable file is fetched again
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
            noteRemoved([id])
        }
        return found
    }

    /// Never over a copy already saved, which a changed pick removes first
    func save(_ lyrics: Lyrics?, for id: String) {
        guard let url = file(id), saved.insert(id).inserted else { return }
        noteAdded(id)
        queue.async {
            let data: Data? = if let lyrics { try? JSONEncoder().encode(lyrics) } else { Data() }
            if let data { url.save(data, log: .playback) }
        }
    }

    /// Asked again if the song is downloaded again or its pick changes
    func remove(_ ids: [String]) {
        asked.subtract(ids)
        failed.subtract(ids)
        noteRemoved(ids)
        let urls = ids.filter { saved.remove($0) != nil }.compactMap { file($0) }
        guard !urls.isEmpty else { return }
        queue.async {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Deletes files of songs neither downloaded nor held as the user's files, nil ids keeping every one
    func load(keeping ids: Set<String>?) async {
        nextLoadID &+= 1
        let loadID = nextLoadID
        activeLoads[loadID] = LoadChanges()
        let directory = directory
        var kept = await onQueue { () -> Set<String> in
            let names = directory.fileNames()
            guard let ids else { return names }
            for name in names.subtracting(ids) { try? FileManager.default.removeItem(at: directory.appending(path: name)) }
            return names.intersection(ids)
        }
        let changes = activeLoads.removeValue(forKey: loadID) ?? LoadChanges()
        // Delete any file that existed on disk if `remove` ran before `saved` knew about it
        let toDelete = kept.intersection(changes.removed).compactMap { file($0) }
        kept.subtract(changes.removed)
        kept.formUnion(changes.added)
        saved = kept
        if !toDelete.isEmpty {
            queue.async {
                for url in toDelete { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    private func noteAdded(_ id: String) {
        for key in activeLoads.keys {
            activeLoads[key]?.removed.remove(id)
            activeLoads[key]?.added.insert(id)
        }
    }

    private func noteRemoved(_ ids: [String]) {
        for key in activeLoads.keys {
            activeLoads[key]?.added.subtract(ids)
            activeLoads[key]?.removed.formUnion(ids)
        }
    }

    /// Nil for an ID that isn't a plain file name, as YouTube's are
    private func file(_ id: String) -> URL? {
        guard !id.isEmpty, id.isYouTubeIDText else { return nil }
        return directory.appending(path: id, directoryHint: .notDirectory)
    }

    /// After queued writes, without holding a thread meanwhile. Someone waits, the launch's last song too, so not at the
    /// queue's own low priority
    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            queue.async(qos: .userInitiated, flags: .enforceQoS) { done.resume(returning: work()) }
        }
    }
}

extension Downloads {
    public func setOnScreen(_ onScreen: Bool) {
        lyrics.onScreen = onScreen
        if onScreen {
            checksPlaylists = true
        } else {
            lyrics.loading?.cancel()
            // Coming back after a suspension mustn't press Play for us
            if let player = lyrics.player, player.isStopped { player.forgetCarryOn() }
        }
    }

    /// One song then the next, never while audio downloads or in Low Data Mode, `reconcile` checks the network
    func fetchLyrics() {
        guard lyrics.onScreen, !constrained, !lyrics.halted, progress.isEmpty, lyrics.loading?.isCancelled != false,
              !music.lyricsHeld(since: .now), let player = lyrics.player
        else { return }
        // Keep failed songs in their original order without rescanning the library after each cache hit
        var retries: [String] = []
        func pending(_ ids: some Sequence<String>, retry: Bool = false) -> String? {
            let lyrics = self.lyrics
            for id in ids where !lyrics.saved.contains(id) && !lyrics.asked.contains(id) {
                if !retry, lyrics.failed.contains(id) {
                    retries.append(id)
                    continue
                }
                guard let held = player.lyricsCache.peek(id), held.picked == player.lyricsPicks[id].untimed else { return id }
                lyrics.asked.insert(id)
                keepLyrics(held.lyrics, for: id)
            }
            return nil
        }

        guard let id = pending(index.songs.keys) ?? pending(files.files.keys) ?? pending(retries, retry: true),
              let song = index.songs[id]?.track ?? files.files[id]?.track
        else { return }
        lyrics.loadingGeneration += 1
        let generation = lyrics.loadingGeneration
        let (picked, fetch) = player.lyricsFetch(for: song, forDownload: true)
        lyrics.loading = Task { [weak self] in
            let result = await Result { try await fetch() }
            guard let self, lyrics.loadingGeneration == generation else { return }
            guard !Task.isCancelled else {
                lyrics.loading = nil
                return
            }
            var touchedNetwork = true
            switch result {
            case .success(let found) where found.provisional:
                // Held sites weren't asked, so it's asked again once downloads resume
                lyrics.failed.insert(id)
                lyrics.halted = true
            case .success(let found):
                touchedNetwork = found.cacheToDisk
                // A pick changed meanwhile is asked again
                guard lyrics.player?.lyricsPicks[id].untimed == picked else { break }
                lyrics.asked.insert(id)
                if found.lyrics != nil || picked.source == nil { keepLyrics(found.lyrics, for: id) }
            case .failure:
                lyrics.failed.insert(id)
                lyrics.halted = true
            }
            // Skip the politeness sleep when the song hit local files or disk cache without touching the network
            if touchedNetwork { try? await Task.sleep(for: lyrics.pause) }
            guard lyrics.loadingGeneration == generation else { return }
            lyrics.loading = nil
            if !Task.isCancelled { reconcile() }
        }
    }

    /// Songs downloaded or held as the user's files only, others stay in the player's cache
    func keepLyrics(_ found: Lyrics?, for id: String) {
        if index.songs[id] != nil || files.has(id) { lyrics.save(found, for: id) }
    }
}
