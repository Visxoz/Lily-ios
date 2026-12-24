import Foundation
import os
import YTMCore

/// Mixes recommendations from a queued song's radio in after every few of the user's own songs, marked so turning
/// Smart Shuffle off takes them out again.
struct SmartShuffle {
    /// The user's own songs between two recommendations.
    static let gaps = 3...4
    /// Own songs ahead that get recommendations, so a long playlist never asks for all.
    static let lookahead = 8
    /// Recently played songs that are not recommended again.
    static let recent = 100

    /// Bumped when the queue is replaced or Smart Shuffle turned off, so a batch asked for an earlier queue is
    /// dropped as it arrives.
    private(set) var generation: UInt64 = 0
    private(set) var fetching = false
    private var pool: [Track] = []
    /// Own songs to pass before the next recommendation; zero picks anew.
    private var gap = 0
    /// IDs in the queue or recently played; rebuilt only when the queue's revision changes.
    private var known: Set<String> = []
    private var knownRevision: Int?
    /// Seeds YouTube already answered for, so exhausted seeds aren't re-fetched on every song start
    private var triedSeeds: Set<String> = []
    private var pendingSeed: String?

    mutating func reset() {
        generation += 1
        abandonFetch()
        pool.removeAll()
        gap = 0
        // Another queue may be at the same revision
        knownRevision = nil
        triedSeeds.removeAll()
    }

    /// For a batch whose task was cancelled, so the next top-up asks again
    mutating func abandonFetch() {
        fetching = false
        pendingSeed = nil
    }

    /// Returns the seed of a batch to ask for when the pool ran dry, and marks it as being fetched. `blocked` is
    /// checked as each is placed, so one blocked after its batch arrived is left out too.
    mutating func topUp(_ queue: inout Queue<Track>, recent: some Sequence<String>, blocked: Blocked) -> String? {
        guard let current = queue.currentIndex, !fetching else { return nil }
        if knownRevision != queue.revision {
            known.removeAll(keepingCapacity: true)
            known.reserveCapacity(queue.count + Self.recent)
            for entry in queue.entries { known.insert(entry.item.id) }
            for id in recent { known.insert(id) }
        }
        var run = queue.isRecommended(at: current) ? 0 : 1
        var ahead = 0
        // Never among the songs the user queued
        var index = queue.queuedEnd
        var dry = false
        // Only before one of the user's own songs, never after the last: a cleared queue stays clear, and autoplay
        // takes over at the end.
        while index < queue.count, ahead < Self.lookahead {
            if queue.isRecommended(at: index) {
                run = 0
                index += 1
                continue
            }
            if gap == 0 {
                gap = Int.random(in: Self.gaps)
            }
            if run >= gap {
                guard let track = fresh(blocked) else {
                    dry = true
                    break
                }
                known.insert(track.id)
                queue.insertRecommended(track, at: index)
                gap = 0
                run = 0
                index += 1
                continue
            }
            run += 1
            ahead += 1
            index += 1
        }
        knownRevision = queue.revision
        guard dry, let seed = Self.seed(queue, blocked, excluding: triedSeeds) else { return nil }
        fetching = true
        pendingSeed = seed
        return seed
    }

    /// Returns whether the batch brought anything new to place; one for an earlier queue is dropped.
    /// `blocked` too, so a batch of only blocked songs doesn't count as new and ask again at once.
    mutating func receive(_ tracks: [Track]?, generation: UInt64, blocked: Blocked) -> Bool {
        guard generation == self.generation else { return false }
        fetching = false
        let seed = pendingSeed
        pendingSeed = nil
        if tracks != nil, let seed { triedSeeds.insert(seed) }
        let added = (tracks ?? []).reversed().filter { !known.contains($0.id) && !blocked.has($0) }
        if pool.isEmpty {
            pool = added
        } else if !added.isEmpty {
            pool.insert(contentsOf: added, at: 0)
        }
        return !pool.isEmpty
    }

    private mutating func fresh(_ blocked: Blocked) -> Track? {
        while let track = pool.popLast() {
            if !known.contains(track.id), !blocked.has(track) { return track }
        }
        return nil
    }

    /// Never a blocked artist's song or one already tried in this queue
    private static func seed(_ queue: Queue<Track>, _ blocked: Blocked, excluding tried: Set<String>) -> String? {
        let entries = queue.entries
        guard !entries.isEmpty else { return nil }
        // Probe randomly first so large playlists avoid allocating and shuffling every index
        for _ in 0..<min(entries.count, 16) {
            let entry = entries[Int.random(in: entries.indices)]
            if !entry.isRecommended, !tried.contains(entry.item.id), entry.item.seedsRadio, !blocked.has(entry.item) {
                return entry.item.id
            }
        }
        return entries.indices.filter { !entries[$0].isRecommended }.shuffled()
            .first {
                let track = entries[$0].item
                return !tried.contains(track.id) && track.seedsRadio && !blocked.has(track)
            }
            .map { entries[$0].item.id }
    }
}

extension PlayerController {
    /// Runs from `prefetchNext`, so at each song start.
    func topUpSmartShuffle() {
        guard jamGuest == nil, !isPlayingStorySoundtrack, settings.value.shuffle == .smart, !holdsUndo,
              downloads.online != false, !downloads.constrained else { return }
        let recent = history.history.tracks.prefix(SmartShuffle.recent).lazy.map(\.id)
        // On a copy, written back only when something was placed: the queue is observed, and most calls place nothing.
        var upcoming = queue
        let seed = smart.topUp(&upcoming, recent: recent, blocked: settings.blocked)
        if upcoming.revision != queue.revision { queue = upcoming }
        guard let seed else { return }
        let generation = smart.generation
        let music = music
        smartShuffleTask?.cancel()
        smartShuffleTask = Task { [weak self] in
            let result = await Result { try await music.radio(videoId: seed) }
            guard let self, !Task.isCancelled else { return }
            smartShuffleTask = nil
            if case .failure(let error) = result {
                Logger.playback.debug("smart shuffle could not fetch recommendations: \(sentence(for: error), privacy: .public)")
            }
            // Nothing new: the next song start asks again from another seed.
            if smart.receive(try? result.get(), generation: generation, blocked: settings.blocked) {
                prefetchNext()
            }
        }
    }
}
