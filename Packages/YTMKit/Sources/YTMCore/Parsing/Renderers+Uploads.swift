import Foundation

extension Renderers {
    /// The account's own uploaded files
    static let uploadType = "MUSIC_VIDEO_TYPE_PRIVATELY_OWNED_TRACK"

    /// Uploads' lists and pages, uploaded albums included
    static func isUploadPage(_ browseId: String) -> Bool {
        browseId.hasPrefix("FEmusic_library_privately_owned_")
    }

    /// Library's selected second tab, the shelf or grid at times in an item section
    static func uploadsShelf(in response: JSON) -> JSON {
        let tabs = response["contents", "singleColumnBrowseResultsRenderer", "tabs"].array.map { $0["tabRenderer"] }
        let tab = tabs.first(where: { $0["selected"].bool == true }) ?? tabs.first ?? .missing
        return tab["content", "sectionListRenderer", "contents"].array.lazy
            .flatMap { [$0] + $0["itemSectionRenderer", "contents"].array }
            .map { $0.first("musicShelfRenderer", "gridRenderer") }
            .first(where: \.exists) ?? .missing
    }
}

extension Card {
    /// YouTube makes no radio of uploads
    public var isUpload: Bool { track?.isUpload ?? Renderers.isUploadPage(id) }

    public var seedsRadio: Bool {
        track?.seedsRadio ?? (!isUpload && kind != .podcast && !(kind == .playlist && id == BuiltInPlaylist.episodesForLater))
    }
}
