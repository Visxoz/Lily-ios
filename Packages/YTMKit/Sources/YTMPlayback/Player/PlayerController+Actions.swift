import Foundation
import os
import YTMCore

/// Starting playback from pages, cards and menus, and the radios that carry a queue on.
extension PlayerController {
    /// The page and queue can share batches even when one gets well ahead of the other
    public typealias PlaylistStep = @Sendable (Page) async throws -> (page: Page, whole: Bool)
    /// A miss leaves the artist's lighter song lookup to the player
    public typealias CardPage = @MainActor @Sendable () async throws -> Page?

    /// Plays from `index`, or with nil from a random track when shuffling and the first when not. `shuffle`, as a
    /// Shuffle button, turns shuffle on first. Answers whether anything played.
    @discardableResult
    public func play(_ tracks: [Track], startAt index: Int? = nil, shuffle: Bool = false) -> Bool {
        guard canReplaceQueue else { return false }
        guard !tracks.isEmpty else {
            say(String(localized: "Nothing to play here"))
            return false
        }
        // A song chosen plays though its artist is blocked.
        let (tracks, index) = tracks.removingSongs(by: settings.blocked, sparing: index)
        guard !tracks.isEmpty else {
            say(String(localized: "Every song here is blocked or filtered out"))
            return false
        }
        if shuffle, settings.value.shuffle == .off {
            // The queue is replaced next, shuffled, so only the setting changes.
            settings.value.shuffle = .on
            applied?.shuffle = .on
            nowPlaying?.showModes(of: settings.value)
        }
        let shuffling = settings.value.shuffle != .off
        replaceQueue(with: tracks, start: index, shuffle: shuffling)
        // Play and Shuffle start a song nobody chose, so a late dislike or AI label still skips it
        if index == nil { pickedId = nil }
        startCurrent(blending: true)
        return true
    }

    /// Plays the section from `index` (or a radio for `.radio`), appending later batches from `rest` without listened
    /// episodes when `hidingListened`
    public func play(
        _ section: TrackSection, at index: Int, rest: Page? = nil, hidingListened: Bool = false, read: PlaylistStep? = nil
    ) {
        guard canReplaceQueue else { return }
        guard section.tracks.indices.contains(index) else { return }
        // Tapping a song keeps the queue, it goes in after the one playing and plays now
        if settings.value.tapKeepsQueue, let current = queue.currentIndex {
            _ = enqueue([section.tracks[index]], next: true)
            return jump(to: current + 1)
        }
        switch section.mode {
        case .section:
            if play(section.tracks, startAt: index), let rest {
                continuePlaylist(rest, hidingListened: hidingListened, read: read ?? music.loadStep)
            }
        case .radio: startRadio(from: section.tracks[index])
        }
    }

    /// A card's first page starts playing as soon as it arrives. Its reader can share each later batch
    /// with the screen, and `whole` only sees the finished playlist.
    public func play(
        _ card: Card, page: CardPage? = nil, read: PlaylistStep? = nil,
        whole: (@MainActor @Sendable (Page) -> Void)? = nil
    ) async {
        guard canReplaceQueue else { return }
        switch card.kind {
        case .song:
            if let track = card.track { startRadio(from: track) }
        // An uploaded artist's page is a list of its songs, loaded a batch at a time as a playlist is
        case .album, .playlist, .podcast,
             .artist where card.route?.isUpload == true:
            guard let route = card.route else { return }
            let local = downloads.page(for: route)
            let music = music
            await playPlaylist({
                do {
                    if let found = try await page?() { return found }
                    try Task.checkCancellation()
                    return try await music.page(route, sorts: [:])
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if let local { return local } else { throw error }
                }
            }, read: read, whole: whole)
        case .artist:
            await loadTracks(of: card, page: page) { $0.play($1) }
        case .genre:
            break
        }
    }

    /// An album or artist's radio starts from the first song on its page
    public func startRadio(from card: Card, page: CardPage? = nil) async {
        guard canReplaceQueue else { return }
        switch card.kind {
        case .playlist:
            if card.seedsRadio { await startRadio(playlistId: YTMusic.radioId(forPlaylist: card.id)) }
        case .song:
            if let track = card.track { startRadio(from: track) }
        case .album, .artist:
            await loadTracks(of: card, page: page) { player, tracks in
                if let first = tracks.first {
                    player.startRadio(from: first)
                } else {
                    player.say(String(localized: "Nothing to play here"))
                }
            }
        case .genre, .podcast:
            break
        }
    }

    /// A fresh page already has the songs, so there's no need to ask YouTube again
    private func loadTracks(
        of card: Card, page: CardPage?,
        then play: @escaping @MainActor (PlayerController, [Track]) -> Void
    ) async {
        let music = music
        await load({
            if let found = try await page?() { return found.headerTracks }
            try Task.checkCancellation()
            return try await music.tracks(of: card)
        }, then: play)
    }

    /// A partly loaded track page plays from the page, shuffled with Shuffle, and adds the rest as it arrives, a
    /// whole page's Shuffle plays its shuffle playlist when it has one
    public func play(_ page: Page, shuffle: Bool = false, read: PlaylistStep? = nil) async {
        guard canReplaceQueue else { return }
        let tracks = page.headerTracks
        if case .tracks? = page.more {
            await playPlaylist({ page }, shuffle: shuffle, read: read)
            return
        }
        guard shuffle, let playlist = page.header?.shufflePlaylistId else {
            play(tracks, shuffle: shuffle)
            return
        }
        let music = music
        // Failing that, the page's own tracks play.
        await load({ (try? await music.playlistTracks(playlist)) ?? [] }) { player, found in
            player.play(found.isEmpty ? tracks : found, shuffle: shuffle)
        }
    }

    /// An artist page's radio, or a playlist's from `YTMusic.radioId(forPlaylist:)`.
    public func startRadio(playlistId: String) async {
        guard canReplaceQueue else { return }
        let music = music
        await load({ try await music.radio(playlistId: playlistId) }, radio: true) { player, tracks in
            let picks = player.radioPicks(tracks)
            // Every song blocked, so `play` says so
            player.play(picks.isEmpty ? tracks : picks)
        }
    }

    /// A song known by its ID alone, as a link gives it, a download or your own file plays at once, offline too, else
    /// its radio leads with it, `seconds` is the link's `t=`.
    public func play(songId: String, at seconds: Int = 0) async {
        guard canReplaceQueue else { return }
        // Only once it plays, so a failed radio leaves the song you're hearing where it was
        func skipIn(_ player: PlayerController) { if seconds > 0 { player.seek(to: Double(seconds)) } }
        if let track = downloads.index.songs[songId]?.track ?? files.files[songId]?.track {
            startRadio(from: track)
            skipIn(self)
        } else {
            let music = music
            await load({ try await music.radio(videoId: songId) }, radio: true) { player, tracks in
                guard let start = tracks.firstIndex(where: { $0.id == songId }) else {
                    return player.say(String(localized: "YouTube couldn't find that song."))
                }
                player.play([tracks[start]] + player.radioPicks(Array(tracks[(start + 1)...])), startAt: 0)
                skipIn(player)
            }
        }
    }

    /// Plays `track` and queues its radio, alone for an upload or episode
    public func startRadio(from track: Track) {
        guard canReplaceQueue else { return }
        // Shuffled, if on, so the radio is shuffled in as it arrives.
        replaceQueue(with: [track], start: 0, shuffle: settings.value.shuffle != .off)
        guard track.seedsRadio else {
            startCurrent(blending: true)
            return
        }
        // Autoplay would otherwise ask for the same radio once this starts.
        playback.extending = true
        startCurrent(blending: true)
        deferRadio(of: track.id)
    }

    /// Holds a song's radio until first sound so its /next call doesn't race the stream resolve
    private func deferRadio(of seed: String) {
        if deferredStart?.generation == playback.generation {
            deferredStart?.radioSeed = seed
        } else if !isStopped {
            queueRadio(of: seed, forAutoplay: false)
        } else {
            playback.extending = false
        }
    }

    /// Starts a deferred radio at once, as when the user skips or dislikes before first sound
    func flushPendingRadio() {
        guard let seed = deferredStart?.radioSeed else { return }
        deferredStart?.radioSeed = nil
        queueRadio(of: seed, forAutoplay: false)
    }

    /// Into an empty queue, they start playing.
    public func playNext(_ tracks: [Track]) {
        insert(tracks, next: true)
    }

    /// Into an empty queue, they start playing.
    public func addToQueue(_ tracks: [Track]) {
        insert(tracks, next: false)
    }

    private func insert(_ tracks: [Track], next: Bool) {
        if jamGuest != nil { return requestJamSongs(tracks, next: next) }
        guard !tracks.isEmpty else { return }
        let starting = queue.isEmpty
        let added = enqueue(tracks, next: next)
        guard let first = added.first else { return say(String(localized: "Already in the queue")) }
        if starting {
            forgetCurrentRefusal()
            startCurrent()
            return
        }
        queueEdited()
        let message = switch (next, added.count) {
        case (true, 1): String(localized: "“\(first.title)” plays next")
        case (true, let count): String(localized: "\(count) songs play next")
        case (false, 1): String(localized: "Added “\(first.title)” to the queue")
        case (false, let count): String(localized: "Added \(count) songs to the queue")
        }
        say(message)
    }

    /// With Avoid duplicates on, songs already waiting are left out or, for Play next, moved up
    private func enqueue(_ tracks: [Track], next: Bool) -> [Track] {
        guard settings.value.avoidQueueDuplicates else {
            queue.enqueue(tracks, next: next)
            return tracks
        }
        return queue.enqueueUnique(tracks, next: next)
    }

    /// Past half the track, within 45 s of its end, or 30 s heard when the length is unknown
    func readyForAutoplayRadio(at position: Double) -> Bool {
        let length = playback.duration
        if length > 0 { return position >= length / 2 || length - position <= 45 }
        return recorder.heardSeconds >= 30
    }

    /// Queues a radio once the last song has played past halfway or nears its end, so early skips cost nothing
    func extendWithRadioIfEnding(at position: Double? = nil) {
        guard jamGuest == nil, !isPlayingStorySoundtrack, sleepTimer != .endOfSong, settings.value.autoplay, repeatMode == .off,
              queue.peekNext(repeat: repeatMode) == nil,
              !playback.extending, autoplayTriedGeneration != playback.generation,
              let seed = queue.current, seed.seedsRadio, exhaustedAutoplaySeed != seed.id,
              readyForAutoplayRadio(at: position ?? currentTime) else { return }
        // Waits out a removal's Undo, unless the song's nearly done so the radio lands in time
        if holdsUndo, playback.duration - (position ?? currentTime) > 15 { return }
        autoplayTriedGeneration = playback.generation
        if downloads.online == false { return queueDownloadsOffline() }
        queueRadio(of: seed.id, forAutoplay: true)
    }

    /// A song's radio that fails falls back on autoplay's. Another queue, or clearing what is up next, cancels it,
    /// so the radio joins only the queue it is for.
    func queueRadio(of seed: String, forAutoplay: Bool) {
        playback.extending = true
        autoplayed = forAutoplay ? (seed, nil) : nil
        let music = music
        extending = Task { [weak self] in
            let result = await Result { try await music.radio(videoId: seed) }
            guard let self, !Task.isCancelled else { return }
            playback.extending = false
            // Taken now either way, so a skip that waited on it never fires later
            let skips = playback.skipDue()
            switch result {
            case .success(let tracks):
                let first = queue.nextId
                appendUnique(tracks)
                if forAutoplay {
                    if queue.nextId == first { exhaustedAutoplaySeed = seed }
                    // Should it still be the radio of this song
                    if autoplayed?.seed == seed { autoplayed?.entries = first..<queue.nextId }
                }
                if skips, queue.nextId > first, let at = queue.currentIndex {
                    let skipped = queue.entries[at]
                    skip(past: skipped.item.id)
                    // The entry of a blocked artist goes, as when skipped at once
                    if settings.blocked.has(skipped.item) { removeEntries { $0.id == skipped.id } }
                }
            case .failure(let error) where forAutoplay:
                autoplayRadioFailed(error)
            case .failure(let error):
                Logger.playback.warning("radio failed: \(sentence(for: error), privacy: .public)")
                // Never from a song skipped past
                if !skips { extendWithRadioIfEnding() }
            }
        }
    }

    func autoplayRadioFailed(_ error: any Error) {
        Logger.playback.warning("autoplay radio failed: \(sentence(for: error), privacy: .public)")
        queueDownloadsOffline()
    }

    /// Once each, as a radio may repeat songs already queued
    func appendUnique(_ tracks: [Track]) {
        var known = Set<String>()
        known.reserveCapacity(queue.count + tracks.count)
        for entry in queue.entries { known.insert(entry.item.id) }
        appendShuffledIn(radioPicks(tracks.filter { known.insert($0.id).inserted }))
    }

    /// Offline, autoplay plays on through the downloads shuffled, less those queued, so a queue holding them all ends
    func queueDownloadsOffline() {
        guard downloads.online == false, settings.value.autoplay, let downloaded = downloads.downloadedTracks else { return }
        var queued = Set<String>()
        queued.reserveCapacity(queue.count)
        for entry in queue.entries { queued.insert(entry.item.id) }
        appendShuffledIn(downloaded.leavingOut(settings.blocked).filter { !queued.contains($0.id) }.shuffled())
    }

    /// While shuffled, among the songs still to play, so one may now be next
    private func appendShuffledIn(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        // Any playlist still loading belongs to the user
        if let jamGuest {
            jamGuest.saved.queue.extend(tracks)
            return
        }
        if case .saved(var saved) = storySoundtrack {
            saved.queue.extend(tracks)
            storySoundtrack = .saved(saved)
            return
        }
        queue.extend(tracks)
        dropStaleNext()
        prefetchNext()
    }

    /// Plays the first page of a playlist and adds the rest as it arrives, a first page by blocked artists alone waiting for
    /// a batch that plays
    private func playPlaylist(
        _ first: @escaping @Sendable () async throws -> Page, shuffle: Bool = false, read: PlaylistStep? = nil,
        whole: (@MainActor @Sendable (Page) -> Void)? = nil
    ) async {
        let read = read ?? music.loadStep
        let blocked = settings.blocked
        await load({
            var page = try await first()
            // Nil until a batch is waited for
            var complete: Bool?
            // Only the tracks each batch adds are checked
            var checked = 0
            while case .tracks? = page.more, !page.headerTracks.isEmpty, page.headerTracks.dropFirst(checked).allSatisfy(blocked.has) {
                checked = page.headerTracks.count
                let step = try await read(page)
                page = step.page
                complete = step.whole
            }
            return (page, complete)
        }) { player, loaded in
            let (page, complete) = loaded
            // A failed batch ends the wait on tracks all blocked
            if complete == false {
                player.say(String(localized: "Couldn't load the rest of this playlist"))
            } else if player.play(page.headerTracks, shuffle: shuffle) {
                // Every batch came in while waiting
                if complete == true, page.more == nil { whole?(page) } else { player.continuePlaylist(page, read: read, whole: whole) }
            }
        }
    }

    /// Adds the rest of a long playlist as each batch arrives, then gives `whole` the playlist unless a batch
    /// failed. Every track but blocked artists' is kept, as a playlist may hold a song twice.
    private func continuePlaylist(
        _ page: Page, hidingListened: Bool = false, read: @escaping PlaylistStep, whole: (@MainActor @Sendable (Page) -> Void)? = nil
    ) {
        guard case .tracks? = page.more, !page.headerTracks.isEmpty else { return }
        // Its own task, so another queue, or clearing what is up next, drops the batches still to come, and nothing
        // else.
        continuing?.cancel()
        continuing = Task { [weak self] in
            var page = page
            var shown = page.headerTracks.count
            var complete = true
            while case .tracks? = page.more {
                guard let step = try? await read(page), !Task.isCancelled, let self else { return }
                page = step.page
                complete = complete && step.whole
                let all = page.headerTracks
                guard all.count > shown else { continue }
                var added = Array(all[shown...]).leavingOut(settings.blocked)
                if hidingListened { added.removeAll { isListened($0) } }
                appendShuffledIn(added)
                shown = all.count
            }
            if complete { whole?(page) }
        }
    }

    /// Loads off the main actor, then plays unless something else was asked for meanwhile.
    private func load<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T, radio: Bool = false,
        then play: @escaping @MainActor (PlayerController, T) -> Void
    ) async {
        pendingPlay?.cancel()
        let task = Task { [weak self] in
            let result = await Result(work)
            guard let self, !Task.isCancelled else { return }
            pendingPlay = nil
            switch result {
            case .success(let value):
                play(self, value)
            case .failure(is CancellationError):
                break
            case .failure(let error):
                let reason = sentence(for: error)
                say(radio ? String(localized: "Couldn't start the radio: \(reason)") : String(localized: "Couldn't load: \(reason)"))
            }
        }
        pendingPlay = task
        await task.value
    }
}
