import os
import YTMAudio
import YTMCore

/// Where songs are sung, by their timed lyrics, so Automix keeps two songs' voices apart.
struct SungSpans {
    /// Songs kept; past it only the current and next stay.
    private static let limit = 8

    /// Nil while asking, untimed or failed.
    private var known: [String: Found?] = [:]
    /// The lookups in flight, by song.
    private var fetching: [String: (serial: UInt64, task: Task<Void, Never>)] = [:]
    /// A miss on disk, so we can pause the network part without forgetting the local check
    private var localChecked: Set<String> = []
    private var serial: UInt64 = 0

    /// Found, or being asked.
    func isAsked(_ id: String) -> Bool {
        known[id] != nil
    }

    func isLocalChecked(_ id: String) -> Bool {
        localChecked.contains(id)
    }

    /// Unmoved by the timing set, a guess if YouTube's rather than the lyrics'
    typealias Found = (spans: [Range<Double>], guess: Bool, exactEnds: [Bool]?)

    /// Nil where unknown.
    func spans(of id: String) -> Found? {
        known[id] ?? nil
    }

    var isEmpty: Bool {
        known.isEmpty && fetching.isEmpty && localChecked.isEmpty
    }

    /// Cancels the lookups of songs not wanted, which are asked afresh should they come back, past the limit forgets
    /// all but those wanted.
    mutating func keep(_ wanted: Set<String>) {
        if !fetching.isEmpty {
            let dropped = fetching.keys.filter { !wanted.contains($0) }
            for id in dropped {
                fetching.removeValue(forKey: id)?.task.cancel()
                known[id] = nil
            }
        }
        if !localChecked.isEmpty { localChecked.formIntersection(wanted) }
        if known.count >= Self.limit { known = known.filter { wanted.contains($0.key) } }
    }

    mutating func cancelNetwork() {
        guard !fetching.isEmpty, !localChecked.isEmpty else { return }
        let dropped = fetching.keys.filter { localChecked.contains($0) }
        for id in dropped {
            fetching.removeValue(forKey: id)?.task.cancel()
            known[id] = nil
        }
    }

    mutating func nextSerial() -> UInt64 {
        serial += 1
        return serial
    }

    mutating func begin(_ id: String, serial: UInt64, _ lookup: Task<Void, Never>) {
        // `.some`, as nil assigned through the subscript would remove the entry.
        known[id] = .some(nil)
        fetching[id] = (serial, lookup)
    }

    mutating func found(_ spans: [Range<Double>]?, guess: Bool = false, exactEnds: [Bool]? = nil, for id: String) -> Bool {
        let exactEnds = spans.flatMap { Sung.normalisedExactEnds(exactEnds, count: $0.count) }
        let old = known[id] ?? nil
        let changed = known[id] == nil || old?.spans != spans
            || (spans != nil && (old?.guess != guess || old?.exactEnds != exactEnds))
        known[id] = .some(spans.map { ($0, guess, exactEnds) })
        localChecked.remove(id)
        // Cancel any older lookup still in flight so a late reply can't overwrite newer spans
        fetching.removeValue(forKey: id)?.task.cancel()
        return changed
    }

    /// Leaves `id` unasked when it missed on disk and we couldn't check the network
    mutating func localMiss(for id: String, serial: UInt64, askingYouTube: Bool = false) {
        guard fetching[id]?.serial == serial else { return }
        localChecked.insert(id)
        if askingYouTube { return }
        fetching[id] = nil
        known[id] = nil
    }

    /// Drops an in-flight lookup after a pick change without marking a miss on disk
    mutating func abandon(_ id: String, serial: UInt64) {
        guard fetching[id]?.serial == serial else { return }
        fetching[id] = nil
        known[id] = nil
    }
}

extension PlayerController {
    /// Looks up where the current and next songs are sung while the next would come in by Automix, by the lyrics
    /// shown where they have come, else by a download's or cached lyrics, else by YouTube's when allowed.
    func prefetchSung() {
        let next = queue.peekNext(repeat: repeatMode)
        guard isAutomixing(to: next) else {
            if !gapless.sung.isEmpty { gapless.sung.keep([]) }
            return
        }
        let playing = [queue.current, next].compactMap(\.self)
        if !gapless.sung.isEmpty { gapless.sung.keep(Set(playing.lazy.map(\.id))) }
        // Not before the first sound, which fetches the next song's lyrics ahead first.
        guard playback.started else { return }
        // Lyrics on their way call this again as they land, so the song isn't asked for twice.
        for track in playing where !track.isEpisode && !loadingLyrics(of: track.id) {
            let id = track.id
            let isNextOnly = id != queue.current?.id
            let picked = lyricsPicks[id].untimed
            if let kept = lyricsCache.value(for: id), kept.picked == picked {
                let detail = kept.lyrics?.sungDetail
                // Copied so cache eviction doesn't lose it before queueing, and updates or clears older lyric spans.
                if !gapless.sung.isAsked(id) || detail != nil || gapless.sung.spans(of: id)?.guess == false {
                    if gapless.sung.found(detail?.spans, exactEnds: detail?.exactEnds, for: id) { pushQueuedSung(for: id) }
                }
                continue
            }
            guard !gapless.sung.isAsked(id), mayAskYouTube(track, nextOnly: isNextOnly) || !gapless.sung.isLocalChecked(id) else { continue }
            let (music, saved, disk) = (music, downloads.lyrics, lyricsDiskCache)
            let serial = gapless.sung.nextSerial()
            let lookup = Task { [weak self] in
                // A download's lyrics or streamed disk cache first, so Automix mixes offline and avoids `/next` + `/browse`
                let kept: Lyrics?? = if let local = await saved.read(id) {
                    local
                } else {
                    await disk.read(id, picked: picked)
                }
                var allowNetwork = false
                if let self, !Task.isCancelled {
                    if lyricsPicks[id].untimed != picked {
                        gapless.sung.abandon(id, serial: serial)
                        prefetchSung()
                    } else if let kept {
                        let detail = kept?.sungDetail
                        if gapless.sung.found(detail?.spans, exactEnds: detail?.exactEnds, for: id) { pushQueuedSung(for: id) }
                    } else {
                        allowNetwork = mayAskYouTube(track, nextOnly: isNextOnly)
                        gapless.sung.localMiss(for: id, serial: serial, askingYouTube: allowNetwork)
                    }
                }
                guard allowNetwork else { return }
                let result = await Result { try await music.sung(videoId: id) }
                guard let self, !Task.isCancelled else { return }
                if case .failure(let error) = result {
                    Logger.playback.debug("\(id, privacy: .private): could not find where it is sung: \(sentence(for: error), privacy: .public)")
                }
                // A failure is kept as no spans, so queue edits offline don't ask again.
                if gapless.sung.found(try? result.get(), guess: true, for: id) { pushQueuedSung(for: id) }
            }
            gapless.sung.begin(id, serial: serial, lookup)
        }
    }

    /// Replans a queued Automix transition once late-arriving lyrics reveal where either song is sung
    private func pushQueuedSung(for id: String) {
        guard let queued = gapless.queued, id == queued.trackID || id == queue.current?.id,
              isAutomixing(to: queue.peekNext(repeat: repeatMode)) else { return }
        audio.updateNextSung(sung(for: .automix, next: queued.trackID))
    }

    /// "End of song" never advances, so sung spans are only fetched and pushed while Automix is active
    private func isAutomixing(to next: Track?) -> Bool {
        !syncingJam && sleepTimer != .endOfSong
            && GaplessScheduler.transition(settings.value.transition, from: queue.current, to: next) == .automix
    }

    /// Where the current and next songs are sung, for Automix alone; by the lyrics shown first, as they may have come
    /// since.
    func sung(for transition: Transition, next id: String) -> Sung {
        guard transition == .automix else { return Sung() }
        func lookup(_ id: String) -> (spans: [Range<Double>], exactEnds: [Bool]?)? {
            let cached = lyricsCache.peek(id).flatMap { $0.picked == lyricsPicks[id].untimed ? $0.lyrics?.sungDetail : nil }
            guard let found = cached.map({ (spans: $0.spans, guess: false, exactEnds: Optional($0.exactEnds)) })
                ?? gapless.sung.spans(of: id) else { return nil }
            let pick = lyricsPicks[id]
            // Moved as the lyrics are, YouTube's guess not by timing set for another source's
            let by = found.guess && (pick.source ?? .youtube) != .youtube ? 0 : lyricsOffset(of: pick)
            let moved = by == 0 ? found.spans : found.spans.map { $0.lowerBound + by..<$0.upperBound + by }
            return (moved, found.exactEnds)
        }
        let current = queue.current.flatMap { lookup($0.id) }
        return Sung(current: current?.spans, next: lookup(id)?.spans, currentExactEnds: current?.exactEnds)
    }

    /// Playing and online unconstrained, the next song only once its stream and version are settled
    private func mayAskYouTube(_ track: Track, nextOnly: Bool) -> Bool {
        isPlaying && mayPrefetchNext
            && (!nextOnly || (prefetchPending == nil && !awaitsSongVersion(track)))
    }

    /// A video next while its song version hasn't been checked yet, is being looked up or is resolving
    private func awaitsSongVersion(_ track: Track) -> Bool {
        guard track.isVideo, track.id != queue.current?.id, !isPickedVersion(track.id), localStream(track.id) == nil else { return false }
        return !songVersions.hasKnown(for: track.id)
            || songVersions.isLooking(for: track.id)
            || songVersion(for: track.id).map { prefetcher.isPending($0.id) } == true
    }

    private func loadingLyrics(of id: String) -> Bool {
        lyricsAhead[id] != nil || (lyricsFor == id && lyrics == .loading)
    }
}
