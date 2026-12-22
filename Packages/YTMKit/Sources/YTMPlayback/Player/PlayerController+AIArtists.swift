import Foundation
import os
import YTMCore

/// Block AI music's list, loaded at start, on the switch and when due on return, never on a timer
extension PlayerController {
    /// On return, daily or sooner after a failure
    public func refreshAIArtistsIfDue() {
        guard let due = aiArtistsDue, due <= .now else { return }
        loadAIArtists(asked: false)
    }

    /// Off forgets the list and YouTube's labels until it is back on, on asks about the song coming up, not the one playing
    func blockAIChanged(to on: Bool) {
        aiArtistsPurgeOwed = on
        guard !on else {
            loadAIArtists(asked: true)
            // Ahead of time, so not in Low Data Mode or while saving power, as prefetching isn't
            if !downloads.constrained, !savingPower, let next = queue.peekNext(repeat: repeatMode), next.id != current?.id {
                // The version picked by hand plays, so it is the one judged
                checkAITag(of: withPickedVersion(next))
            }
            return
        }
        aiArtistsLoad?.cancel()
        settings.listed = nil
        aiArtistsFailures = 0
        aiArtistsDue = nil
        for lookup in aiTagLookups.values { lookup.task.cancel() }
        aiTagLookups.removeAll()
        settings.tagged.removeAll()
        aiUntagged.removeAll()
    }

    /// Asks once a session whether YouTube labels a song AI, a video by the known song version that would play in its place.
    /// True when it took `entry` out at once, so nothing more is fetched for it
    @discardableResult
    func checkAITag(of entry: Track) -> Bool {
        let spared = settings.value.sparedArtists
        guard settings.value.blockAI, !entry.isUpload, !entry.isEpisode,
              let song = entry.isVideo ? songVersions.knownSong(for: entry.id) : entry, !song.isVideo,
              aiUntagged.value(for: song.id) == nil,
              // A video that stays itself is judged as itself, which is never asked about
              !entry.isVideo || maySwap(entry),
              !song.isBy(anyOf: spared),
              !entry.isVideo || !entry.isBy(anyOf: spared)
        else { return false }
        let id = song.id
        // A video coming up after its song was found AI goes without asking again
        let found = settings.tagged.contains(id)
        guard !found || !settings.tagged.contains(entry.id) else { return false }
        // Blocked some other way, the song never replaces the video, which plays as itself
        guard found || !entry.isVideo || !settings.blocked.has(song) else { return false }
        if aiTagLookups[id] != nil {
            aiTagLookups[id]?.ids.insert(entry.id)
            return false
        }
        let ids: Set = [id, entry.id]
        if found {
            tagAI(ids)
            // The video stays should it be picked by hand
            return !holdsPicked(ids)
        }
        // A version picked by hand plays whatever it is, as does a song picked by hand
        guard downloads.online != false, !isPickedVersion(id), !holdsPicked(ids) else { return false }
        let music = music
        let task = Task { [weak self] in
            let result = await Result { try await music.isAITagged(videoId: id) }
            // A cancelled lookup leaves the map alone, as one started since may be in it
            guard let self, !Task.isCancelled, let ids = aiTagLookups.removeValue(forKey: id)?.ids,
                  settings.value.blockAI else { return }
            switch result {
            // A version picked by hand meanwhile plays whatever it is
            case .success(true): if !isPickedVersion(id) { tagAI(ids) }
            case .success(false): aiUntagged.set((), for: id)
            case .failure(let error): Logger.playback.debug("could not ask whether the song is AI: \(sentence(for: error), privacy: .public)")
            }
        }
        aiTagLookups[id] = (task: task, ids: ids)
        return false
    }

    /// Cancels in-flight AI tag lookups that are neither the current track nor the next one up
    func cancelStaleAITagLookups() {
        guard !aiTagLookups.isEmpty else { return }
        var keep = Set<String>()
        func add(_ track: Track?) {
            guard let track else { return }
            keep.insert(track.id)
            if track.isVideo, let song = songVersions.knownSong(for: track.id) {
                keep.insert(song.id)
            }
        }
        add(current)
        add(queue.peekNext(repeat: repeatMode).map(withPickedVersion))
        for (id, lookup) in aiTagLookups where !keep.contains(id) {
            lookup.task.cancel()
            aiTagLookups.removeValue(forKey: id)
        }
    }

    /// Tags first, so what refills the queue leaves them out too
    private func tagAI(_ ids: Set<String>) {
        settings.tagged.formUnion(ids)
        leaveOutFound(Blocked(spared: settings.value.sparedArtists, tagged: ids), of: ids)
    }

    /// `asked` tells a waiting user of failure, a stale copy serves at once, refetched after `ready`
    func loadAIArtists(asked: Bool, after ready: @escaping @Sendable () async -> Void = {}) {
        guard settings.value.blockAI else { return }
        aiArtistsLoad?.cancel()
        aiArtistsDue = nil
        aiArtistsLoad = Task { [weak self, held = settings.listed != nil, store] in
            var (held, asked) = (held, asked)
            while true {
                let result = await Result { [held] in try await AIArtists.load(held: held, store: store, after: ready) }
                // A load already done when cancelled still gets here
                guard let self, !Task.isCancelled, settings.value.blockAI else { return }
                switch result {
                case .success(let loaded):
                    // First, so Smart Shuffle's top-up after the purge honours it
                    settings.listed = loaded.listed
                    // Only after the switch goes on, launch and daily loads leave the queue alone
                    if aiArtistsPurgeOwed { leaveOut(Blocked(listed: loaded.listed, spared: settings.value.sparedArtists)) }
                    aiArtistsFailures = 0
                    // Never zero once held so this ends, nil meanwhile so a refresh can't restart it
                    guard loaded.due == .zero else {
                        // Owed until a fresh list, so artists it adds to a stale copy go too
                        aiArtistsPurgeOwed = false
                        aiArtistsDue = .now + loaded.due
                        return
                    }
                    (held, asked) = (true, false)
                case .failure(let error):
                    Logger.playback.warning("could not load the AI artists list: \(sentence(for: error), privacy: .public)")
                    if asked { say(String(localized: "Couldn't get the AI music list. It will be tried again.")) }
                    aiArtistsDue = .now + Self.aiArtistsRetry(after: aiArtistsFailures)
                    aiArtistsFailures += 1
                    return
                }
            }
        }
    }

    /// Spares the playing song, unlike blocking an artist
    func leaveOut(_ blocked: Blocked) {
        if jamGuest != nil { filterJamPlayback(blocked) }
        removeEntries { blocked.has($0.item) }
        downloads.leaveOut(blocked)
    }

    /// 15 minutes, doubling per failure in a row, up to a day
    static func aiArtistsRetry(after failures: Int) -> Duration {
        min(.seconds(15 * 60) * (1 << min(failures, 7)), AIArtists.freshFor)
    }
}
