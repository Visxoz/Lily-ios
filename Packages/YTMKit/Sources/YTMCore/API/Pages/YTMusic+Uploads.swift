import Foundation

extension YTMusic {
    /// The account's uploads, songs a batch at a time
    @concurrent
    func uploadsPage(_ route: Route) async throws -> Page {
        let (title, browseId, songs) = switch route {
        case .libraryUploads: (String(localized: "Uploads"), "FEmusic_library_privately_owned_tracks", true)
        case .libraryUploadedAlbums: (String(localized: "Uploaded albums"), "FEmusic_library_privately_owned_releases", false)
        default: throw YTMError(.notFound, String(localized: "This page doesn't exist."))
        }
        try await requireSignIn("Sign in to see your uploads.")
        let shelf = Renderers.uploadsShelf(in: try await innerTube.browse(browseId))
        let header = PageHeader(label: String(localized: "Library"), title: title)
        if songs { return Self.songsPage(header, LibraryList.items(shelf), next: Renderers.continuation(shelf)) }
        return Self.cardsPage(header, try await libraryCards(shelf, all: true))
    }
}
