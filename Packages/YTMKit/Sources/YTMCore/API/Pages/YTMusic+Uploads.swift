import Foundation

extension YTMusic {
    private static let uploadsSignIn: LocalizedStringResource = "Sign in to see your uploads."

    /// The account's uploads, songs a batch at a time
    @concurrent
    func uploadsPage(_ route: Route) async throws -> Page {
        let (title, browseId, songs) = switch route {
        case .libraryUploads: (String(localized: "Uploads"), "FEmusic_library_privately_owned_tracks", true)
        case .libraryUploadedAlbums: (String(localized: "Uploaded albums"), "FEmusic_library_privately_owned_releases", false)
        case .libraryUploadedArtists: (String(localized: "Uploaded artists"), "FEmusic_library_privately_owned_artists", false)
        default: throw YTMError(.notFound, String(localized: "This page doesn't exist."))
        }
        try await requireSignIn(Self.uploadsSignIn)
        let shelf = Renderers.uploadsShelf(in: try await innerTube.browse(browseId))
        let header = PageHeader(label: String(localized: "Library"), title: title)
        if songs { return Self.songsPage(header, LibraryList.items(shelf), next: Renderers.continuation(shelf)) }
        return Self.cardsPage(header, try await libraryCards(shelf, all: true))
    }

    @concurrent
    func uploadedArtistPage(_ id: String) async throws -> Page {
        try await requireSignIn(Self.uploadsSignIn)
        return Self.uploadedArtist(try await innerTube.browse(id))
    }

    /// An uploaded artist's songs, a batch at a time
    static func uploadedArtist(_ response: JSON) -> Page {
        let shelf = Renderers.uploadsShelf(in: response)
        let header = PageHeader(label: String(localized: "Artist"), title: response["header", "musicHeaderRenderer", "title"].text ?? "")
        return songsPage(header, LibraryList.items(shelf), next: Renderers.continuation(shelf))
    }
}
