import Foundation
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
    private var fetching: [String: Task<Void, Never>] = [:]

    /// Found, or being asked.
    func isAsked(_ id: String) -> Bool {
        known[id] != nil
    }

    /// Unmoved by the timing set, a guess if YouTube's rather than the lyrics'
    typealias Found = (spans: [Range<Double>], guess: Bool)

    /// Nil where unknown.
    func spans(of id: String) -> Found? {
        known[id] ?? nil
    }

    /// Cancels the lookups of songs not wanted, which are asked afresh should they come back; past the limit, forgets
    /// all but those wanted.
    mutating func keep(_ wanted: Set<String>) {
        for (id, task) in fetching where !wanted.contains(id) {
            task.cancel()
            fetching[id] = nil
            known[id] = nil
        }
        if known.count >= Self.limit { known = known.filter { wanted.contains($0.key) } }
    }

    mutating func begin(_ id: String, _ lookup: Task<Void, Never>) {
        // `.some`, as nil assigned through the subscript would remove the entry.
        known[id] = .some(nil)
        fetching[id] = lookup
    }

    mutating func found(_ spans: [Range<Double>]?, guess: Bool = false, for id: String) {
        known[id] = .some(spans.map { ($0, guess) })
        // Cancel any superseded in-flight fetch so its late result cannot overwrite newer spans
        fetching.removeValue(forKey: id)?.cancel()
    }
}

extension PlayerController {
    /// Looks up where the current and next songs are sung while the next would come in by Automix: by the lyrics
    /// shown, where they have come, else by a download's saved lyrics, else by YouTube's.
    func prefetchSung() {
        let next = queue.peekNext(repeat: repeatMode)
        let playing = [queue.current, next].compactMap(\.self)
        let automix = isAutomixing(to: next)
        gapless.sung.keep(automix ? Set(playing.map(\.id)) : [])
        // Not before the first sound, which fetches the next song's lyrics ahead first.
        guard playback.started, automix else { return }
        // Lyrics on their way call this again as they land, so the song isn't asked for twice.
        for track in playing where !track.isEpisode && !awaitsSongVersion(track) && !loadingLyrics(of: track.id) {
            let id = track.id
            if let kept = lyricsCache[id] {
                // Copied, as the lyrics cache may be emptied before the song is queued, upgrading any earlier failed lookup
                if !gapless.sung.isAsked(id) || kept?.sung != nil {
                    gapless.sung.found(kept?.sung, for: id)
                }
                pushQueuedSung(for: id)
                continue
            }
            guard !gapless.sung.isAsked(id) else { continue }
            let (music, saved) = (music, downloads.lyrics)
            let lookup = Task { [weak self] in
                // A download's lyrics first, so it mixes offline too
                let kept = await saved.read(id)
                let result = await Result {
                    if let kept { return kept?.sung }
                    return try await music.sung(videoId: id)
                }
                guard let self, !Task.isCancelled else { return }
                if case .failure(let error) = result {
                    Logger.playback.debug("\(id, privacy: .public): could not find where it is sung: \(sentence(for: error), privacy: .public)")
                }
                // A failure is kept as no spans, so queue edits offline don't ask again.
                gapless.sung.found(try? result.get(), guess: kept == nil, for: id)
                pushQueuedSung(for: id)
            }
            gapless.sung.begin(id, lookup)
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
        sleepTimer != .endOfSong
            && GaplessScheduler.transition(settings.value.transition, from: queue.current, to: next) == .automix
    }

    /// Where the current and next songs are sung, for Automix alone; by the lyrics shown first, as they may have come
    /// since.
    func sung(for transition: Transition, next id: String) -> Sung {
        guard transition == .automix else { return Sung() }
        let spans = { (id: String) -> [Range<Double>]? in
            guard let found = self.lyricsCache[id].flatMap({ $0?.sung }).map({ (spans: $0, guess: false) }) ?? self.gapless.sung.spans(of: id) else { return nil }
            let pick = self.lyricsPicks[id]
            // Moved as the lyrics are, YouTube's guess not by timing set for another source's
            let by = found.guess && (pick.source ?? .youtube) != .youtube ? 0 : pick.seconds
            return by == 0 ? found.spans : found.spans.map { $0.lowerBound + by..<$0.upperBound + by }
        }
        return Sung(current: queue.current.flatMap { spans($0.id) }, next: spans(id))
    }

    /// A video next while its song version, asked for in its place, is still being looked for or resolved.
    private func awaitsSongVersion(_ track: Track) -> Bool {
        guard track.isVideo, track.id != queue.current?.id, localStream(track.id) == nil else { return false }
        return songVersions.isLooking(for: track.id) || songVersion(for: track.id).map { prefetcher.isPending($0.id) } == true
    }

    private func loadingLyrics(of id: String) -> Bool {
        lyricsAhead.contains(id) || (lyricsFor == id && lyrics == .loading)
    }
}
