import Foundation

extension Settings {
    public func quality(metered: Bool) -> AudioQuality {
        metered ? meteredQuality : quality
    }

    /// The preset the speed, pitch and reverb make up, nil for none. Setting nil turns a preset off, back to 1x
    public var speedPreset: SpeedPreset? {
        get {
            guard !keepsPitch else { return nil }
            return SpeedPreset.allCases.first { $0.speed == speed && ($0 != .slowed || reverb != .hall) }
        }
        set {
            let old = speedPreset
            guard newValue != old else { return }
            // Slowed + reverb takes the hall with it, even one chosen before, and Slowed with a hall is that preset
            if old == .slowedReverb || newValue == .slowed && reverb == .hall { reverb = .off }
            if newValue == .slowedReverb { reverb = .hall }
            (speed, keepsPitch) = (newValue?.speed ?? 1, newValue == nil)
        }
    }

    /// Blocks `artist`, or unblocks it, answering whether it is now blocked.
    public mutating func toggleBlock(_ artist: ArtistRef) -> Bool {
        let blocking = !blockedArtists.contains(where: artist.matches)
        if blocking { blockedArtists.append(artist) } else { blockedArtists.removeAll(where: artist.matches) }
        return blocking
    }

    /// By video ID alone, answering whether it is now blocked
    public mutating func toggleBlock(song track: Track) -> Bool {
        let blocking = !blockedSongs.contains { $0.id == track.id }
        if blocking {
            blockedSongs.append(Card(kind: .song, id: track.id, title: track.title, subtitle: track.artistNames))
        } else {
            blockedSongs.removeAll { $0.id == track.id }
        }
        return blocking
    }

    public var blockedSongIDs: Set<String> { Set(blockedSongs.lazy.map(\.id)) }

    /// Kept slim like blocked songs, with no art or track, so the file stays small
    public mutating func hideFromSpeedDial(_ card: Card) {
        guard !hiddenFromSpeedDial.contains(where: card.matches) else { return }
        hiddenFromSpeedDial.append(Card(kind: card.kind, id: card.id, title: card.title, subtitle: card.subtitle))
    }

    /// A full player takes no more
    public mutating func togglePlayerButton(_ action: PlayerAction) {
        if playerButtons.remove(action) == nil, playerButtons.count < Self.maxPlayerButtons {
            playerButtons.insert(action)
        }
    }

    /// Replaces a same-named preset in any case, false for an empty name or full list
    public mutating func saveEqualiserPreset(named name: String) -> Bool {
        guard let name = Self.named(name) else { return false }
        let preset = EqualiserPreset(name: name, gains: equaliserGains)
        if let index = equaliserPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            equaliserPresets[index] = preset
        } else if equaliserPresets.count < Self.maxEqualiserPresets {
            equaliserPresets.append(preset)
        } else {
            return false
        }
        return true
    }

    /// Exact match, as the menu shows the name
    public mutating func removeEqualiserPreset(named name: String) {
        equaliserPresets.removeAll { $0.name == name }
    }

    /// The pins, for the account they were made on only.
    public func pins(for account: Account?) -> [Card] {
        owns(account) ? pinned : []
    }

    /// The folders, for the pins' account only
    public func folders(for account: Account?) -> [PlaylistFolder] {
        owns(account) ? folders : []
    }

    private func owns(_ account: Account?) -> Bool {
        guard let account, let owner = pinsAccount else { return false }
        return Self.same(owner, account)
    }

    /// Makes `account`'s pins and folders the ones in use, parking another account's, unclaimed ones go to the first
    /// account seen
    public mutating func keepPins(for account: Account) {
        defer { pinsAccount = account }
        if let owner = pinsAccount {
            guard !Self.same(owner, account) else { return }
            parkedPins.removeAll { Self.same($0.account, owner) }
            if !pinned.isEmpty || !folders.isEmpty { parkedPins.append(ParkedPins(account: owner, pinned: pinned, folders: folders)) }
        } else if !pinned.isEmpty || !folders.isEmpty {
            // Claimed over any it had parked, as a restore replaces them
            parkedPins.removeAll { Self.same($0.account, account) }
            return
        }
        let parked = parkedPins.firstIndex { Self.same($0.account, account) }.map { parkedPins.remove(at: $0) }
        (pinned, folders) = (parked?.pinned ?? [], parked?.folders ?? [])
    }

    /// Files `card` in folder `id`, out of any other; left where it was should the folder have gone
    public mutating func file(_ card: Card, in id: UUID, for account: Account) {
        keepPins(for: account)
        guard let at = folders.firstIndex(where: { $0.id == id }) else { return }
        unfile(card)
        folders[at].playlists.append(card)
    }

    /// Needs no account, as a playlist may go before the account loads
    public mutating func unfile(_ card: Card) {
        for at in folders.indices { folders[at].playlists.removeAll(where: card.matches) }
    }

    /// So a renamed playlist shows its new title in its folder
    public mutating func retitle(playlist id: String, to title: String) {
        for at in folders.indices {
            for row in folders[at].playlists.indices where folders[at].playlists[row].kind == .playlist && folders[at].playlists[row].id == id {
                folders[at].playlists[row].title = title
            }
        }
    }

    /// The new folder, holding `card` if given, nil for an empty name
    public mutating func addFolder(named name: String, filing card: Card?, for account: Account) -> PlaylistFolder? {
        guard let name = Self.named(name) else { return nil }
        keepPins(for: account)
        if let card { unfile(card) }
        let folder = PlaylistFolder(name: name, playlists: card.map { [$0] } ?? [])
        folders.append(folder)
        return folder
    }

    /// Ignores an empty name
    public mutating func renameFolder(_ id: UUID, to name: String) {
        guard let name = Self.named(name), let at = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[at].name = name
    }

    /// Its playlists go back to Library
    public mutating func removeFolder(_ id: UUID) {
        folders.removeAll { $0.id == id }
    }

    /// Trimmed, nil when nothing is left
    static func named(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Pins or unpins `card` for `account`, answering whether it is now pinned.
    public mutating func togglePin(_ card: Card, for account: Account) -> Bool {
        keepPins(for: account)
        let pinning = !pinned.contains(where: card.matches)
        if pinning { pinned.append(card) } else { pinned.removeAll(where: card.matches) }
        return pinning
    }

    /// Remembers `id`'s order first, dropping the oldest past the cap, its own order is just forgotten
    public mutating func setListSort(_ id: String, by sort: LibrarySort, reversed: Bool) {
        listSorts.removeAll { $0.id == id }
        guard sort != .added || reversed else { return }
        listSorts.insert(ListSort(id: id, by: sort, reversed: reversed), at: 0)
        if listSorts.count > Self.maxListSorts { listSorts.removeLast(listSorts.count - Self.maxListSorts) }
    }

    /// By handle, as two accounts of one person may share a name; by name only between accounts without channels.
    public static func same(_ a: Account?, _ b: Account?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return a.handle == nil && b.handle == nil ? a.name == b.name : a.handle == b.handle
    }
}
