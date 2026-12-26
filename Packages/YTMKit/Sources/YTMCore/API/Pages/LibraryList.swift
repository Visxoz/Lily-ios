import Foundation

/// Keyed by name in the settings
public enum LibraryList: String, CaseIterable, Codable, CodingKeyRepresentable, Sendable {
    case playlists, albums, artists, songs, podcasts

    public init?(_ route: Route) {
        guard let list = Self.allCases.first(where: { $0.route == route }) else { return nil }
        self = list
    }

    /// The list a section shows, on Library by its title as the podcasts' cards can be playlists
    public init?(_ section: Section, on route: Route) {
        switch route {
        case .library:
            guard let list = Self.allCases.first(where: { $0.title == section.title }) else { return nil }
            self = list
        case .libraryUploadedAlbums:
            self = .albums
        case .libraryPodcasts:
            // Episodes keep their own order, only the shows sort
            guard case .cards = section else { return nil }
            self = .podcasts
        default:
            self.init(route)
        }
    }

    /// Artist, year, album and length only where the cards or rows name them
    var sorts: [LibrarySort] {
        switch self {
        case .albums: [.added, .title, .artist, .year]
        case .songs: [.added, .title, .artist, .album, .duration]
        case .playlists, .artists, .podcasts: [.added, .title]
        }
    }

    /// Those that order a preview cut short too, as the phone sorts whole lists only, and the one chosen
    public func sorts(whole: Bool, chosen: LibrarySort) -> [LibrarySort] {
        sorts.filter { whole || $0 == chosen || $0 == .added || sortedByYouTube($0) }
    }

    /// Whether YouTube sends it in that order, so its preview is too, playlists and podcasts having no known A to Z
    /// params, the rest sorted on the phone, whole lists only
    public func sortedByYouTube(_ sort: LibrarySort) -> Bool {
        sort == .title && self != .playlists && self != .podcasts
    }

    public var route: Route {
        switch self {
        case .playlists: .libraryPlaylists
        case .albums: .libraryAlbums
        case .artists: .libraryArtists
        case .songs: .librarySongs
        case .podcasts: .libraryPodcasts
        }
    }

    var title: String {
        switch self {
        case .playlists: String(localized: "Playlists")
        case .albums: String(localized: "Albums")
        case .artists: String(localized: "Artists")
        case .songs: String(localized: "Songs")
        case .podcasts: String(localized: "Podcasts")
        }
    }

    /// Opens the list as YouTube Music's library does, recently added first or A to Z where YouTube sorts it
    func token(_ sort: LibrarySort) -> String {
        let alphabetical: Int64 = sortedByYouTube(sort) ? 1 : 0
        // Field 5 holds the order then its direction, newest first or A to Z
        var params = Protobuf.field(48, Protobuf.field(5, Protobuf.field(1, alphabetical) + Protobuf.field(2, 1 - alphabetical)))
        if self != .podcasts { params += Protobuf.field(100, 1) }
        let browse = Protobuf.field(2, Data(browseId.utf8)) + Protobuf.field(3, Data(params.base64EncodedString().utf8))
        return Protobuf.field(80_226_972, browse).base64EncodedString().replacingOccurrences(of: "=", with: "%3D")
    }

    private var browseId: String {
        switch self {
        case .playlists: "FEmusic_liked_playlists"
        case .albums: "FEmusic_liked_albums"
        case .artists: "FEmusic_library_corpus_artists"
        case .songs: "FEmusic_liked_videos"
        case .podcasts: "FEmusic_library_non_music_audio_list"
        }
    }

    /// The first batch comes in a section list, or as the grid or shelf's own continuation.
    static func shelf(in response: JSON) -> JSON {
        let list = Renderers.sectionList(in: response)
        guard list.exists else { return response["continuationContents"].onlyValue?.value ?? .missing }
        return list["contents"].array.lazy.compactMap(\.onlyValue)
            .first { $0.key == "gridRenderer" || $0.key == "musicShelfRenderer" }?.value ?? .missing
    }

    static func items(_ shelf: JSON) -> [JSON] {
        shelf.first("items", "contents").array
    }

    static func likedMusicCard(_ response: JSON, language: String = InnerTube.english) -> Card? {
        let shelf = Renderers.trackShelf(in: response)
        guard shelf.exists else { return nil }
        let header = Renderers.detailHeader(in: response)
        let count = Renderers.continuation(shelf) == nil
            ? Renderers.tracks(shelf["contents"].array, context: ItemContext(language: language)).count
            : Renderers.trackCount(header)
        let label = String(localized: "Auto playlist")
        return Card(
            kind: .playlist, id: BuiltInPlaylist.likedMusic, title: String(localized: "Liked music"),
            subtitle: count.map { "\(label) • \(Formatting.songs($0))" } ?? label,
            thumbnail: Thumbnail.pick(Thumbnail.list(in: header), edge: Thumbnail.card)
        )
    }
}
