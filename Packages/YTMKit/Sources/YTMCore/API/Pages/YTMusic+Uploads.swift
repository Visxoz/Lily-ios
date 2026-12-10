import Foundation

extension YTMusic {
    private static let uploadsSignIn: LocalizedStringResource = "Sign in to see your uploads."

    @concurrent
    func uploadsPage(_ route: Route) async throws -> Page {
        let (title, browseId, songs) = switch route {
        case .libraryUploads: (String(localized: "Uploads"), "FEmusic_library_privately_owned_tracks", true)
        case .libraryUploadedAlbums: (String(localized: "Uploaded albums"), "FEmusic_library_privately_owned_releases", false)
        case .libraryUploadedArtists: (String(localized: "Uploaded artists"), "FEmusic_library_privately_owned_artists", false)
        default: throw YTMError(.notFound, String(localized: "This page doesn't exist."))
        }
        let locale = innerTube.currentLocale()
        let shelf = Renderers.uploadsShelf(in: try await accountRequest(Self.uploadsSignIn) {
            try await innerTube.browse(browseId, fieldMask: FieldMasks.uploads(includeDeleteMenu: songs), locale: locale)
        })
        let header = PageHeader(label: String(localized: "Library"), title: title)
        if songs { return Self.songsPage(header, shelf, language: locale.hl) }
        return Self.cardsPage(header, try await libraryCards(shelf, all: true, locale: locale))
    }

    @concurrent
    func uploadedArtistPage(_ id: String) async throws -> Page {
        let locale = innerTube.currentLocale()
        return Self.uploadedArtist(
            try await accountRequest(Self.uploadsSignIn) {
                try await innerTube.browse(id, fieldMask: FieldMasks.uploadedArtist, locale: locale)
            },
            language: locale.hl
        )
    }

    static func uploadedArtist(_ response: JSON, language: String = InnerTube.english) -> Page {
        let shelf = Renderers.uploadsShelf(in: response)
        let header = PageHeader(label: String(localized: "Artist"), title: response["header", "musicHeaderRenderer", "title"].text ?? "")
        return songsPage(header, shelf, language: language)
    }
}
