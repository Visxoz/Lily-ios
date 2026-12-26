import Foundation
import YTMCore

extension Route {
    nonisolated var listsPlaylists: Bool { self == .library || self == .libraryPlaylists }
    /// The Library list whose order this page follows, uploaded albums going with Albums
    nonisolated var librarySortList: LibraryList? { LibraryList(self) ?? (self == .libraryUploadedAlbums ? .albums : nil) }
    nonisolated var sortsLibrary: Bool { self == .library || librarySortList != nil }
    nonisolated var isPodcast: Bool {
        if case .podcast = self { true } else { false }
    }
    /// Pages whose order is kept by ID, fixed names for local ones so they never clash with YouTube's
    var listID: String? {
        switch self {
        case .playlist(let id), .album(let id): id
        case .libraryUploads: "uploads"
        case .libraryUploadedArtists: "uploadedArtists"
        case .downloads: "downloads"
        case .yourFiles: "yourFiles"
        case .localPlaylist(let id): "local:\(id.uuidString)"
        case .folder(let id): "folder:\(id.uuidString)"
        default: nil
        }
    }
    var listsUploadedSongs: Bool { self == .libraryUploads || isUpload }
    static let uploadLists: [Route] = [.libraryUploads, .libraryUploadedAlbums, .libraryUploadedArtists]
    var listsUploads: Bool { Self.uploadLists.contains(self) }
    /// Library's pages and playlists, whose loaded rows a search field narrows
    var searchesRows: Bool {
        switch self {
        case .library, .libraryPlaylists, .libraryAlbums, .libraryArtists, .librarySongs, .libraryUploads, .libraryUploadedAlbums,
             .libraryUploadedArtists, .libraryPodcasts, .history, .downloads, .yourFiles, .folder, .localPlaylist, .playlist: true
        default: false
        }
    }
    /// Library and its See all pages of cards.
    var showsPinBadges: Bool {
        switch self {
        case .library, .libraryPlaylists, .libraryAlbums, .libraryArtists, .libraryPodcasts, .libraryUploadedAlbums, .libraryUploadedArtists, .folder: true
        default: false
        }
    }
    /// Long track lists and search results load more as the reader nears the end
    var pagesOnScroll: Bool {
        switch self {
        case .search, .playlist, .librarySongs, .podcast: true
        default: false
        }
    }
    var isSearchKind: Bool {
        if case .search(_, _?) = self { true } else { false }
    }
    var isLibrarySearch: Bool {
        if case .search(_, let kind?) = self { kind.scoped } else { false }
    }
    var isSearch: Bool {
        if case .search = self { true } else { false }
    }
    /// What Hide podcasts clears, History keeping plays made
    var losesPodcasts: Bool { listsPlaylists || isHome || isSearch }
}
