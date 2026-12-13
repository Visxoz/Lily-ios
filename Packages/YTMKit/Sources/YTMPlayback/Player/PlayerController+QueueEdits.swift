import Foundation
import YTMCore

/// Offsets are the queue's entry indices, as SwiftUI's `onMove` and `onDelete` give them.
extension PlayerController {
    /// As `onMove` reports a drag; the song playing may move too.
    public func moveQueue(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        if queue.move(fromOffsets: offsets, toOffset: destination) { queueEdited() }
    }

    /// Removes the entries at `offsets`, all but the song playing.
    @discardableResult
    public func removeFromQueue(atOffsets offsets: IndexSet) -> Queue<Track>.Taken? {
        holdingUndo(queue.removeMany(offsets))
    }

    /// Undoes a removal or Clear, false once the queue has changed since
    public func putBack(_ taken: Queue<Track>.Taken) -> Bool {
        guard queue.putBack(taken) else { return false }
        queueEdited()
        return true
    }

    /// A little past the app's toast, `AppModel.toastFor`, so keep the two in step
    static let undoFor = Duration.seconds(6)

    var holdsUndo: Bool {
        guard let undoHold else { return false }
        return undoHold.revision == queue.revision && ContinuousClock.now < undoHold.until
    }

    /// From the tick, Smart Shuffle only tops up on a queue change, so a hold that timed out gets its missed one now
    func undoHoldEnded() {
        let timedOut = undoHold?.revision == queue.revision
        undoHold = nil
        if timedOut, settings.value.shuffle == .smart { queueEdited() }
    }

    /// Held before `queueEdited`, whose Smart Shuffle top-up would otherwise refuse the Undo at once
    private func holdingUndo(_ taken: Queue<Track>.Taken?) -> Queue<Track>.Taken? {
        guard taken != nil else { return nil }
        undoHold = (queue.revision, .now + Self.undoFor)
        queueEdited()
        return taken
    }

    /// Moves the entries to right after the song playing, in their queue order.
    public func playNext(queueOffsets offsets: IndexSet) {
        if queue.playNextMany(offsets) { queueEdited() }
    }

    /// Also drops the rest of a playlist, or a radio, still on its way.
    @discardableResult
    public func clearUpcoming() -> Queue<Track>.Taken? {
        continuing?.cancel()
        cancelExtending()
        return holdingUndo(queue.clearUpcoming())
    }

    /// Saves the queue as a private playlist, such as "Queue 14 November 2026", answering its card for Library to
    /// show at once, as YouTube's list of playlists takes a while to hold one just made. Signed in only.
    public func saveQueueAsPlaylist() async -> Card? {
        await savePlaylist(String(localized: "Queue \(Date.now.formatted(date: .long, time: .omitted))"), songs: Array(queue.items))
    }

    /// Saves `songs` as a private playlist, toasting the outcome
    public func savePlaylist(_ title: String, songs: [Track]) async -> Card? {
        let ids = songs.map(\.id)
        guard !ids.isEmpty else { return nil }
        let thumbnail = songs.lazy.compactMap(\.thumbnail).first
        say(String(localized: "Saving \(ids.count) songs as a playlist…"))
        let id: String, saved: Int
        do {
            id = try await music.createPlaylist(title: title, videoIds: ids)
            saved = ids.count
            say(String(localized: "Saved as “\(title)”"))
        } catch let partly as PartlySaved {
            id = partly.playlistId
            saved = partly.saved
            say(String(localized: "Saved only the first \(saved) songs to “\(title)”: \(sentence(for: partly.reason))"))
        } catch {
            say(String(localized: "Couldn't save the playlist: \(sentence(for: error))"))
            return nil
        }
        let subtitle = "\(String(localized: "Playlist")) • \(Formatting.songs(saved))"
        return Card(kind: .playlist, id: id, title: title, subtitle: subtitle, thumbnail: thumbnail)
    }

    func queueEdited() {
        dropStaleNext()
        persistSoon()
        prefetchNext()
    }

    /// Takes the artists' songs out of the queue and skips the one playing; one paused stays, as skipping would play.
    func leaveOutBlocked(_ blocked: Blocked) {
        // First, so the skip lands on a song kept.
        removeEntries { blocked.has($0.item) }
        guard let at = queue.currentIndex, blocked.has(queue.entries[at].item) else { return }
        let playing = queue.entries[at]
        // Paused too, so Play doesn't end in its radio.
        dropAutoplayRadio(of: playing.item.id)
        guard isPlaying else { return }
        skip(past: playing.item.id)
        // Its entry, spared while it played.
        removeEntries { $0.id == playing.id }
    }

    /// A block found late, as a dislike or YouTube's AI label, leaves the queue alone should `ids` hold the song picked by hand
    func leaveOutFound(_ blocked: Blocked, of ids: Set<String>) {
        downloads.leaveOut(blocked)
        if !holdsPicked(ids) { leaveOutBlocked(blocked) }
    }

    /// Whether `ids` hold the song last chosen by hand
    func holdsPicked(_ ids: Set<String>) -> Bool {
        pickedId.map { ids.contains($0) } == true
    }

    /// Drops the radio autoplay queued or is fetching from a song rejected, with Smart Shuffle's picks put in since.
    func dropAutoplayRadio(of id: String) {
        guard let radio = autoplayed, radio.seed == id else { return }
        autoplayed = nil
        // Still on its way, it would join behind the song skipped to.
        guard let entries = radio.entries else { return cancelExtending() }
        removeEntries { entries.contains($0.id) || ($0.isRecommended && $0.id >= entries.lowerBound) }
    }

    /// All but the current entry; the queue is left untouched when none match, so its observers aren't woken.
    func removeEntries(where drop: (Queue<Track>.Entry) -> Bool) {
        let (entries, current) = (queue.entries, queue.currentIndex)
        let matching = entries.indices.filter { $0 != current && drop(entries[$0]) }
        guard !matching.isEmpty else { return }
        queue.removeMany(matching)
        queueEdited()
    }

    /// Drops the song queued in the player should it no longer be next.
    func dropStaleNext() {
        if let queued = gapless.queued, queued.trackID != queue.peekNext(repeat: repeatMode)?.id {
            dropQueuedNext()
        }
    }
}
