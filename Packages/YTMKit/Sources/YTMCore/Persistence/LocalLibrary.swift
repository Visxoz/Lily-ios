import Foundation

/// Playlists and saved albums kept on the phone, as YouTube keeps none without an account
public struct LocalLibrary: Codable, Equatable, Sendable {
    /// Newest first
    public private(set) var playlists: [LocalPlaylist] = []
    /// Albums and playlists saved, newest first
    public private(set) var saved: [Card] = []

    public init() {}

    /// A playlist or album that won't read loses only itself
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        playlists = file.readEach(.playlists) ?? []
        saved = file.readEach(.saved) ?? []
    }

    public func playlist(_ id: UUID) -> LocalPlaylist? {
        playlists.first { $0.id == id }
    }

    /// For the playlist picker, each marked when it holds every one of `ids`
    public func options(adding ids: [String]) -> [PlaylistOption] {
        playlists.map { playlist in
            let held = Set(playlist.tracks.map(\.id))
            return PlaylistOption(id: playlist.id.uuidString, title: playlist.title, contains: ids.allSatisfy(held.contains))
        }
    }

    /// Nil for an empty title
    @discardableResult
    public mutating func create(_ title: String, with tracks: [Track]) -> UUID? {
        guard let title = Settings.named(title) else { return nil }
        let playlist = LocalPlaylist(title: title)
        playlists.insert(playlist, at: 0)
        add(tracks, to: playlist.id)
        return playlist.id
    }

    /// Songs it holds already are left out, so a song is in it once
    public mutating func add(_ tracks: [Track], to id: UUID) {
        guard let at = playlists.firstIndex(where: { $0.id == id }) else { return }
        var held = Set(playlists[at].tracks.map(\.id))
        playlists[at].tracks += tracks.filter { held.insert($0.id).inserted }.map(\.unrated)
    }

    public mutating func remove(_ tracks: [Track], from id: UUID) {
        guard let at = playlists.firstIndex(where: { $0.id == id }) else { return }
        let gone = Set(tracks.map(\.id))
        playlists[at].tracks.removeAll { gone.contains($0.id) }
    }

    /// Moves `song`, by ID, to where the one at `target` is
    public mutating func move(_ song: String, to target: Int, in id: UUID) {
        guard let at = playlists.firstIndex(where: { $0.id == id }), playlists[at].tracks.indices.contains(target),
              let from = playlists[at].tracks.firstIndex(where: { $0.id == song }), from != target else { return }
        playlists[at].tracks.insert(playlists[at].tracks.remove(at: from), at: target)
    }

    /// Ignores an empty title
    public mutating func rename(_ id: UUID, to title: String) {
        guard let title = Settings.named(title), let at = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[at].title = title
    }

    public mutating func delete(_ id: UUID) {
        playlists.removeAll { $0.id == id }
    }

    public func isSaved(_ card: Card) -> Bool {
        saved.contains(where: card.matches)
    }

    /// Answers whether it is saved now
    public mutating func toggleSaved(_ card: Card) -> Bool {
        guard !isSaved(card) else {
            saved.removeAll(where: card.matches)
            return false
        }
        saved.insert(card, at: 0)
        return true
    }
}

public struct LocalPlaylist: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public internal(set) var title: String
    /// Each song once
    public internal(set) var tracks: [Track]

    init(title: String) {
        id = UUID()
        self.title = title
        tracks = []
    }

    /// A song that won't read loses only itself
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        id = try file.decode(UUID.self, forKey: .id)
        title = try file.decode(String.self, forKey: .title)
        tracks = file.readEach(.tracks) ?? []
    }
}
