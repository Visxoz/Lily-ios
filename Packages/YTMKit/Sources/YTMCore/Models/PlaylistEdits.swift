import Foundation

// Edits to the account's own playlists and library, shown on its pages at once. Pure, so the app's optimistic edits
// and their undoing are tested here.

/// Who can see a playlist.
public enum PlaylistPrivacy: String, Codable, CaseIterable, Hashable, Sendable {
    case `public` = "PUBLIC"
    case unlisted = "UNLISTED"
    case `private` = "PRIVATE"
}

/// Where a song moved in the account's own playlist lands.
public enum Successor: Equatable, Sendable {
    /// Before this entry.
    case before(String)
    /// Last.
    case end

    /// The entry `YTMusic.moveInPlaylist` takes; nil for last.
    public var entry: String? {
        if case .before(let entry) = self { entry } else { nil }
    }
}

extension Page {
    /// Takes the entry out of the page's songs: where it was, the song, and the entry that followed it.
    public mutating func takeEntry(_ entry: String) -> (at: Int, track: Track, next: String?)? {
        guard let taken = takeSong(where: { $0.setVideoId == entry }) else { return nil }
        recount(-1)
        return (taken.at, taken.track, taken.next?.setVideoId)
    }

    /// Puts `track` among the page's songs before the entry `before`, last without one, or at `at` should that
    /// entry be gone too; answers where. Nil should the songs hold it already, as a fresh copy would.
    public mutating func putEntry(_ track: Track, before: String?, at: Int) -> Int? {
        let put = putSong(track, unless: { $0.setVideoId == track.setVideoId }) { tracks in
            before.map { before in tracks.firstIndex { $0.setVideoId == before } ?? min(at, tracks.count) } ?? tracks.count
        }
        if put != nil { recount(1) }
        return put
    }

    /// Takes the entries out in one go, answering where each was in order, nil with none there
    public mutating func takeEntries(_ entries: Set<String>) -> [(at: Int, track: Track)]? {
        let isTaken = { (track: Track) in track.setVideoId.map { entries.contains($0) } == true }
        guard let taken = editSongs({ tracks -> [(at: Int, track: Track)]? in
            let taken = tracks.enumerated().filter { isTaken($0.element) }.map { (at: $0.offset, track: $0.element) }
            guard !taken.isEmpty else { return nil }
            tracks.removeAll(where: isTaken)
            return taken
        }) else { return nil }
        recount(-taken.count)
        return taken
    }

    /// Puts what `takeEntries` took back where it was, answering how many, nil when a fresh copy holds them all
    @discardableResult
    public mutating func putEntries(_ taken: [(at: Int, track: Track)]) -> Int? {
        guard !taken.isEmpty else { return nil }
        let put = editSongs { tracks -> Int? in
            var existing = Set<String?>(minimumCapacity: tracks.count + taken.count)
            for track in tracks { existing.insert(track.setVideoId) }
            // takeEntries gives ascending positions, so copy each stretch of surviving songs just once
            var restored: [Track] = []
            var remaining = tracks[...]
            for entry in taken where existing.insert(entry.track.setVideoId).inserted {
                if restored.isEmpty { restored.reserveCapacity(tracks.count + taken.count) }
                if entry.at < restored.count {
                    // Keep insertion order for callers supplying positions out of sequence
                    restored.insert(entry.track, at: max(0, entry.at))
                    continue
                }
                let before = min(entry.at - restored.count, remaining.count)
                restored.append(contentsOf: remaining.prefix(before))
                remaining = remaining.dropFirst(before)
                restored.append(entry.track)
            }
            guard !restored.isEmpty else { return nil }
            restored.append(contentsOf: remaining)
            let added = restored.count - tracks.count
            tracks = restored
            return added
        }
        guard let put else { return nil }
        recount(put)
        return put
    }

    /// Later copies of a song, the same video or the same title and artist within 2 s as a video and its song,
    /// live and remix versions are titled apart so stay, only entries are answered as only they can be removed
    public var duplicates: [Track] {
        let tracks = headerTracks
        var videos = Set<String>(minimumCapacity: tracks.count)
        var titled: [String: [Track]] = [:]
        return tracks.filter { track in
            let title = track.title.folded
            if !videos.insert(track.id).inserted || titled[title]?.contains(where: { Self.sameSong($0, track) }) == true {
                return track.setVideoId != nil
            }
            titled[title, default: []].append(track)
            return false
        }
    }

    private static func sameSong(_ kept: Track, _ track: Track) -> Bool {
        guard let first = kept.duration, let second = track.duration, abs(first - second) <= 2 else { return false }
        return kept.isBy(anyOf: track.artists)
    }

    /// Uncounted as History shows no count
    public mutating func takeHistoryRow(_ token: String) -> (at: Int, track: Track)? {
        takeRow(\.historyToken, token)
    }

    /// Unless the songs hold it already
    public mutating func putHistoryRow(_ track: Track, at: Int) -> Int? {
        putRow(track, by: \.historyToken, at: at)
    }

    /// By `uploadEntity`
    public mutating func takeUpload(_ entity: String) -> (at: Int, track: Track)? {
        guard let taken = takeRow(\.uploadEntity, entity) else { return nil }
        reword(taken.track, back: false)
        return taken
    }

    /// Unless the songs hold it already
    public mutating func putUpload(_ track: Track, at: Int) -> Int? {
        guard let put = putRow(track, by: \.uploadEntity, at: at) else { return nil }
        reword(track, back: true)
        return put
    }

    /// Moves the entry before `before`, as `putEntry` places it: from where to where, and the entry that followed it.
    public mutating func shiftEntry(_ entry: String, before: String?, at: Int) -> (from: Int, to: Int, next: String?)? {
        guard let (from, track, next) = takeEntry(entry), let to = putEntry(track, before: before, at: at) else { return nil }
        return (from, to, next)
    }

    /// The entry the song at `from` lands before once at `to`. Nil where that can't be said: beside a song without
    /// an entry ID, or past the songs loaded while the playlist has more than that.
    public func successor(from: Int, to: Int) -> Successor? {
        let tracks = headerTracks
        var rest = tracks
        if rest.indices.contains(from) { rest.remove(at: from) }
        guard rest.indices.contains(to) else {
            return (header?.count ?? 0) <= tracks.count ? .end : nil
        }
        return rest[to].setVideoId.map(Successor.before)
    }

    /// The page with `live`'s saved and subscribed flags, as a copy fetched before they changed may not have them.
    public func keepingLibraryState(of live: Page?) -> Page {
        guard let live = live?.header, header != nil else { return self }
        var page = self
        page.header?.saved = live.saved
        page.header?.subscribed = live.subscribed
        return page
    }

    /// Shows the album or playlist saved by `id`, or the artist subscribed to by it, as `on`; false for a page that
    /// changes by another ID, or none.
    public mutating func setInLibrary(subscribe: Bool, id: String, on: Bool) -> Bool {
        guard let header else { return false }
        if subscribe {
            guard header.subscribed != nil, header.channelId == id else { return false }
            self.header?.subscribed = on
        } else {
            guard header.saved != nil, header.playlistId == id else { return false }
            self.header?.saved = on
        }
        return true
    }

    /// Answers where it was, the song and the one after it
    private mutating func takeSong(where matching: (Track) -> Bool) -> (at: Int, track: Track, next: Track?)? {
        editSongs { tracks -> (at: Int, track: Track, next: Track?)? in
            guard let at = tracks.firstIndex(where: matching) else { return nil }
            let track = tracks.remove(at: at)
            return (at, track, tracks.indices.contains(at) ? tracks[at] : nil)
        }
    }

    private mutating func takeRow(_ key: KeyPath<Track, String?>, _ value: String) -> (at: Int, track: Track)? {
        takeSong(where: { $0[keyPath: key] == value }).map { ($0.at, $0.track) }
    }

    private mutating func putRow(_ track: Track, by key: KeyPath<Track, String?>, at: Int) -> Int? {
        putSong(track, unless: { $0[keyPath: key] == track[keyPath: key] }) { min(at, $0.count) }
    }

    /// Nil if a song `matching` is there already, as in a fresh copy
    private mutating func putSong(_ track: Track, unless matching: (Track) -> Bool, at index: ([Track]) -> Int) -> Int? {
        editSongs { tracks -> Int? in
            guard !tracks.contains(where: matching) else { return nil }
            let at = index(tracks)
            tracks.insert(track, at: at)
            return at
        }
    }

    private mutating func editSongs<R>(_ edit: (inout [Track]) -> R?) -> R? {
        guard header != nil, case .tracks(var section)? = sections.first, let result = edit(&section.tracks) else { return nil }
        sections[0] = .tracks(section)
        return result
    }

    /// The header's songs, worded last, as they are now `track` went or came back
    private mutating func reword(_ track: Track, back: Bool) {
        guard let meta = header?.meta, !meta.isEmpty else { return }
        let tracks = headerTracks
        let length = Formatting.length(of: tracks)
        let change = back ? -1 : 1
        let said = Formatting.songs(tracks.count + change, seconds: length + change * (track.duration ?? 0))
        guard meta.hasSuffix(said) else { return }
        header?.meta = String(meta.dropLast(said.count)) + Formatting.songs(tracks.count, seconds: length)
        if header?.count != nil { header?.count = tracks.count }
    }

    /// Counts `change` more songs in the header, whose count takes in those past the ones loaded.
    private mutating func recount(_ change: Int) {
        let count = header?.count.map { max($0 + change, 0) }
        let meta = Formatting.playlistMeta(count: count, tracks: headerTracks, whole: more == nil)
        header?.count = count
        header?.meta = meta
    }
}

extension Route {
    /// `stack` without `gone`, nor the repeats that leaves side by side, so going back never lands on it.
    public static func forgetting(_ gone: Route, in stack: [Route]) -> [Route] {
        stack.filter { $0 != gone }.reduce(into: []) { kept, route in
            if kept.last != route { kept.append(route) }
        }
    }
}
