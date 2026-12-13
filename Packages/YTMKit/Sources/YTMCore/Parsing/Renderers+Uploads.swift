import Foundation

extension Renderers {
    /// The account's own uploaded files
    static let uploadType = "MUSIC_VIDEO_TYPE_PRIVATELY_OWNED_TRACK"

    /// Uploads' lists and pages, uploaded albums included
    static func isUploadPage(_ browseId: String) -> Bool {
        browseId.hasPrefix("FEmusic_library_privately_owned_")
    }

    static let uploadedAlbumPrefix = "FEmusic_library_privately_owned_release_detail"
    static let uploadedArtistPrefix = "FEmusic_library_privately_owned_artist_detail"

    /// A row's Delete song confirmation carries it, found by its command as the menu's order varies
    static func uploadEntity(in renderer: JSON) -> String? {
        for item in renderer["menu", "menuRenderer", "items"].elements {
            if let id = item[
                "menuNavigationItemRenderer", "navigationEndpoint", "confirmDialogEndpoint", "content", "confirmDialogRenderer",
                "confirmButton", "buttonRenderer", "command", "musicDeletePrivatelyOwnedEntityCommand", "entityId"
            ].string, id.hasPrefix("t_po_") {
                // A song's alone, an album's `b_po_` one would delete the whole album
                return id
            }
        }
        return nil
    }

    /// The selected tab's shelf or grid, at times in an item section
    static func uploadsShelf(in response: JSON) -> JSON {
        sectionList(in: response)["contents"].array.lazy
            .flatMap { [$0] + $0["itemSectionRenderer", "contents"].array }
            .map { $0.first("musicShelfRenderer", "gridRenderer") }
            .first(where: \.exists) ?? .missing
    }
}

extension Card {
    /// YouTube makes no radio of uploads
    var isUpload: Bool { track?.isUpload ?? Renderers.isUploadPage(id) }

    public var seedsRadio: Bool {
        track?.seedsRadio ?? (!isUpload && kind != .podcast && !(kind == .playlist && id == BuiltInPlaylist.episodesForLater))
    }
}
