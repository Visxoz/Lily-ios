import Foundation
import os

// Explore's pages are the same for every account, so are asked signed out.

extension YTMusic {
    private static let moodsAndGenresCache = SessionCache<ContentLocale, MoodsAndGenres>()

    @concurrent
    func explorePage() async throws -> Page {
        async let albums = newAlbums()
        async let videos = newVideos()
        let chips = try await moodsAndGenres()
        let sections: [Section?] = [
            .cards(String(localized: "Moods & moments"), chips.moods, layout: .chipRows, more: .moodsAndGenres),
            .cards(String(localized: "New albums & singles"), await albums, layout: .carousel, more: .newReleases),
            .cards(String(localized: "Genres"), chips.genres, layout: .chipRows, more: .moodsAndGenres),
            // All of them, so keeping to the account's artists leaves more than a shelf's few, cut on screen
            .tracks(String(localized: "New music videos"), await videos, mode: .radio),
        ]
        return Page(sections: sections.compactMap(\.self))
    }

    @concurrent
    func genrePage(params: String) async throws -> Page {
        let locale = innerTube.currentLocale()
        let response = try await innerTube.browse(
            "FEmusic_moods_and_genres_category", params: params, authenticated: false,
            fieldMask: FieldMasks.genrePage, locale: locale
        )
        let sections = Renderers.sections(Renderers.sectionList(in: response), context: ItemContext(language: locale.hl)).compactMap { section -> Section? in
            guard case .cards(let shelf) = section else { return nil }
            return .cards(shelf.title, shelf.cards.filter { $0.kind == .playlist }, layout: .carousel, more: shelf.more)
        }
        return Page(header: PageHeader(label: String(localized: "Genre"), title: Self.headerTitle(response) ?? ""), sections: sections)
    }

    @concurrent
    func moodsAndGenresPage() async throws -> Page {
        let chips = try await moodsAndGenres()
        let sections: [Section?] = [
            .cards(String(localized: "Moods & moments"), chips.moods, layout: .chips),
            .cards(String(localized: "Genres"), chips.genres, layout: .chips),
        ]
        return Page(header: PageHeader(title: String(localized: "Moods & genres")), sections: sections.compactMap(\.self))
    }

    @concurrent
    func newReleasesPage() async throws -> Page {
        try await browsePage("FEmusic_new_releases", params: nil, authenticated: false, shownTitle: String(localized: "New releases"))
    }

    @concurrent
    func chartsPage() async throws -> Page {
        let locale = innerTube.currentLocale()
        return try await browsePage(
            Charts.browseId, params: Charts.params, formData: Charts.formData(region: locale.gl),
            authenticated: false, shownTitle: String(localized: "Charts"), locale: locale
        )
    }

    static let shelfLimit = 20

    func moodsAndGenres() async throws -> MoodsAndGenres {
        let locale = innerTube.currentLocale()
        return try await Self.moodsAndGenresCache.value(for: locale) { [innerTube] in
            if let saved = MoodsCache.shared.load(for: locale) { return saved }
            let fetched = try MoodsAndGenres(try await innerTube.browse(
                "FEmusic_moods_and_genres", authenticated: false, fieldMask: FieldMasks.moodsAndGenres, locale: locale
            ))
            MoodsCache.shared.save(fetched, for: locale)
            return fetched
        }
    }

    static let newAlbumsId = "FEmusic_new_releases_albums"
    static let newVideosId = "FEmusic_new_releases_videos"

    func exploreFeed() async -> ExploreFeed {
        ExploreFeed(await browseSections(ExploreFeed.browseId))
    }

    func newReleaseAlbums() async -> [Card] {
        await browseSections("FEmusic_new_releases").cards(.album)
    }

    func newAlbums() async -> [Card] {
        await browseSections(Self.newAlbumsId).cards(.album)
    }

    private func newVideos() async -> [Track] {
        await browseSections(Self.newVideosId).cards(.song).compactMap(\.track)
    }

    func charts() async throws -> Charts {
        let locale = innerTube.currentLocale()
        let response = try await innerTube.browse(
            Charts.browseId, params: Charts.params, formData: Charts.formData(region: locale.gl),
            authenticated: false, fieldMask: FieldMasks.browse(authenticated: false), locale: locale
        )
        return Charts(Renderers.sections(Renderers.sectionList(in: response), context: ItemContext(language: locale.hl)))
    }

    private func browseSections(_ id: String) async -> [Section] {
        let locale = innerTube.currentLocale()
        guard let response = try? await innerTube.browse(
            id, authenticated: false, fieldMask: FieldMasks.browse(authenticated: false), locale: locale
        ) else {
            return []
        }
        return Renderers.sections(Renderers.sectionList(in: response), context: ItemContext(language: locale.hl))
    }

    private static func headerTitle(_ response: JSON) -> String? {
        response["header", "musicHeaderRenderer", "title"].text
    }
}

/// The shelves `FEmusic_explore` holds that signed-out Home needs, matched by route and card kind rather than titles
struct ExploreFeed: Sendable {
    static let browseId = "FEmusic_explore"

    var trending: [Track]
    var albums: [Card]
    var genres: [Card]

    init(_ sections: [Section]) {
        // Popular episodes arrives as a track shelf too, so skip episode shelves when finding Trending
        let songShelves = sections.compactMap { section -> TrackSection? in
            guard case .tracks(let shelf) = section, !shelf.tracks.areEpisodes else { return nil }
            return shelf
        }
        let trendingShelf = songShelves.first { if case .playlist? = $0.more { true } else { false } } ?? songShelves.first
        trending = trendingShelf?.tracks ?? []

        let cardShelves = sections.compactMap { section -> CardSection? in
            if case .cards(let shelf) = section { shelf } else { nil }
        }
        let albumShelf = cardShelves.first {
            Self.isNewReleases($0.more) && $0.cards.contains { $0.kind == .album }
        } ?? cardShelves.first { $0.cards.contains { $0.kind == .album } }
        albums = albumShelf?.cards.filter { $0.kind == .album } ?? []

        let genreShelf = cardShelves.first {
            $0.more == .moodsAndGenres && $0.cards.contains { $0.kind == .genre }
        } ?? cardShelves.first { $0.cards.contains { $0.kind == .genre } }
        genres = genreShelf?.cards.filter { $0.kind == .genre } ?? []
    }

    private static func isNewReleases(_ route: Route?) -> Bool {
        guard let route else { return false }
        return switch route {
        case .newReleases: true
        case .browse(let id, _): id == YTMusic.newAlbumsId
        default: false
        }
    }
}

/// The last two grids of `FEmusic_moods_and_genres`, moods first.
struct MoodsAndGenres: Codable, Equatable, Sendable {
    var moods: [Card]
    var genres: [Card]

    init(moods: [Card], genres: [Card]) {
        self.moods = moods
        self.genres = genres
    }

    /// Throws for a reply with no chips, so it isn't kept for the session.
    init(_ response: JSON) throws {
        let grids = Renderers.sectionList(in: response)["contents"].array.suffix(2).map { section in
            section["gridRenderer", "items"].array.compactMap { Renderers.genreCard($0["musicNavigationButtonRenderer"]) }
        }
        // With a single grid, it is the moods.
        moods = grids.first ?? []
        genres = grids.count > 1 ? grids[1] : []
        guard !moods.isEmpty || !genres.isEmpty else {
            throw YTMError(.parse, String(localized: "YouTube's moods & genres couldn't be read."))
        }
    }

    var all: [Card] { moods + genres }
}

/// Persists `MoodsAndGenres` per locale in Caches for a week so Explore skips refetching static chips across launches
struct MoodsCache: Sendable {
    static let shared = MoodsCache(
        directory: URL.cachesDirectory.appending(path: "moods", directoryHint: .isDirectory)
    )
    static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    static let limit = 4
    private static let log = Logger(subsystem: "Lily", category: "MoodsCache")

    private struct Saved: Codable, Sendable {
        let fetchedAt: Date
        let value: MoodsAndGenres
    }

    let directory: URL

    func load(for locale: ContentLocale, now: Date = .now) -> MoodsAndGenres? {
        guard let data = try? Data(contentsOf: url(for: locale)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data),
              !saved.value.moods.isEmpty || !saved.value.genres.isEmpty
        else { return nil }
        let age = now.timeIntervalSince(saved.fetchedAt)
        guard age >= 0, age < Self.maxAge else { return nil }
        return saved.value
    }

    func save(_ value: MoodsAndGenres, for locale: ContentLocale, fetchedAt: Date = .now) {
        guard let data = try? JSONEncoder().encode(Saved(fetchedAt: fetchedAt, value: value)) else { return }
        guard url(for: locale).save(data, log: Self.log) else { return }
        FileStore.trimDirectory(directory, keeping: Self.limit)
    }

    func url(for locale: ContentLocale) -> URL {
        let raw = locale.gl.map { "\(locale.hl)-\($0)" } ?? locale.hl
        let safe = String(raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        return directory.appending(path: "moods-\(safe.isEmpty ? InnerTube.english : safe).json", directoryHint: .notDirectory)
    }
}

/// Shelves whose "More" opens a playlist are chart lists (top songs, then trending); the rest hold the chart
/// playlists and the top artists.
struct Charts: Sendable {
    static let browseId = "FEmusic_charts"
    static let params = "sgYPRkVtdXNpY19leHBsb3Jl"

    static func formData(region: String?) -> [String: Any]? {
        region.map { ["selectedValues": [$0]] }
    }

    /// The chart lists come without tracks, so trending is read from here.
    var trendingPlaylistId: String?
    /// The trending chart's own tracks, should there be no such playlist.
    var trendingTracks: [Track]
    var artists: [Card]

    init(_ sections: [Section]) {
        let isChartList = { (section: Section) -> Bool in
            if case .playlist? = section.more { true } else { false }
        }
        let others = sections.filter { !isChartList($0) }
        trendingPlaylistId = others.cards(.playlist).first { $0.id.hasPrefix("OLAK") }?.id
            ?? others.cards(.playlist).first { $0.title.hasPrefix("Trending") }?.id
        trendingTracks = sections.filter(isChartList).dropFirst().first.map(\.tracks) ?? []
        artists = others.cards(.artist)
    }
}

private extension Section {
    var tracks: [Track] {
        if case .tracks(let s) = self { s.tracks } else { [] }
    }
}

private extension [Section] {
    func cards(_ kind: CardKind) -> [Card] {
        var seen = Set<String>()
        var result: [Card] = []
        for section in self {
            guard case .cards(let shelf) = section else { continue }
            for card in shelf.cards where card.kind == kind && seen.insert(card.id).inserted {
                result.append(card)
            }
        }
        return result
    }
}

extension Route {
    /// Explore and the new releases it opens, which may keep to the account's artists
    public var listsNewReleases: Bool {
        switch self {
        case .explore, .newReleases: true
        case .browse(let id, _): id == YTMusic.newAlbumsId || id == YTMusic.newVideosId
        default: false
        }
    }
}

/// Your artists' new releases, Release Radar's then theirs in YouTube's lists once Library's artists are read
public struct YourReleases: Hashable, Sendable {
    let radar: [Card]
    let artists: LibraryArtists?

    public init(radar: [Card], artists: LibraryArtists?) {
        (self.radar, self.artists) = (radar, artists)
    }

    /// Playlists and the like are no artist's, so stay
    func keeps(_ card: Card) -> Bool {
        artists?.made(card) ?? (card.kind != .album && card.kind != .song)
    }
}

extension Page {
    /// Explore's videos cut to a shelf, and given `yours` the first album list leads with the radar's and lists keep
    /// to theirs, kept though emptied for a header or the message, but Explore's videos go beside its albums
    public func releases(keepingTo yours: YourReleases?) -> Page {
        let albums = sections.firstIndex { section in
            if case .cards(let shelf) = section { shelf.cards.contains { $0.kind == .album } } else { false }
        }
        var page = self
        page.sections = sections.indices.compactMap { at in
            switch sections[at] {
            case .tracks(var shelf):
                if let yours { shelf.tracks.removeAll { yours.artists?.made($0) != true } }
                shelf.tracks = Array(shelf.tracks.prefix(YTMusic.shelfLimit))
                return shelf.tracks.isEmpty && albums != nil ? nil : .tracks(shelf)
            case .cards(var shelf):
                guard let yours else { return sections[at] }
                shelf.cards.removeAll { !yours.keeps($0) }
                if at == albums {
                    let radar = Set(yours.radar.map(\.id))
                    shelf.cards = yours.radar + shelf.cards.filter { !radar.contains($0.id) }
                }
                return .cards(shelf)
            }
        }
        return page
    }
}

/// The account's Library artists and those of its songs, by channel ID or else by name whatever its case, accents or
/// width
public struct LibraryArtists: Hashable, Codable, Sendable {
    private let ids: Set<String>
    private let names: Set<String>
    /// The songs' artists alone, kept so an edit to Artists needn't read the songs again
    let credited: Set<ArtistRef>

    init(_ cards: [Card], _ credited: Set<ArtistRef> = []) {
        let artists = cards.filter { $0.kind == .artist }
        self.credited = credited
        ids = Set(artists.map(\.id) + credited.compactMap(\.id))
        names = Set(artists.map { Self.folded($0.title) } + credited.map { Self.folded($0.name) })
    }

    private static func folded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Nil for a card no artist makes
    func made(_ card: Card) -> Bool? {
        switch card.kind {
        case .album: credits(card.albumArtist)
        case .song: card.track.map { made($0) }
        default: nil
        }
    }

    func made(_ track: Track) -> Bool {
        track.artists.contains { artist in artist.id.map(ids.contains) == true || credits(artist.name) }
    }

    /// Any name in a credit of several, each run of them tried whole so a name holding a comma or ampersand counts
    func credits(_ credit: String) -> Bool {
        let credit = Self.folded(credit)
        let cuts = (credit.ranges(of: ", ") + credit.ranges(of: " & ")).sorted { $0.lowerBound < $1.lowerBound }
        let starts = [credit.startIndex] + cuts.map(\.upperBound)
        let ends = cuts.map(\.lowerBound) + [credit.endIndex]
        // Oxford commas overlap two cuts, so an end may come before its start
        return starts.indices.contains { first in
            ends[first...].contains { starts[first] <= $0 && names.contains(String(credit[starts[first]..<$0])) }
        }
    }
}

actor SessionCache<Key: Equatable & Sendable, Value: Sendable> {
    private var cached: (key: Key, value: Value)?
    private var fetching: (key: Key, task: Task<Value, any Error>)?

    func value(for key: Key, _ fetch: @escaping @Sendable () async throws -> Value) async throws -> Value {
        if let cached, cached.key == key { return cached.value }
        if let fetching, fetching.key == key { return try await fetching.task.value }
        fetching?.task.cancel()
        let task = Task { try await fetch() }
        fetching = (key, task)
        defer { if fetching?.task == task { fetching = nil } }
        let fetched = try await task.value
        if fetching?.task == task { cached = (key, fetched) }
        return fetched
    }
}
