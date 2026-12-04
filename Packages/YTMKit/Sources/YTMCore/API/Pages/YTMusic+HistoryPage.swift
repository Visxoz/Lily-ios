import Foundation

extension YTMusic {
    /// The account's history, so plays on other devices show too; only the first page YouTube sends.
    @concurrent
    func historyPage() async throws -> Page {
        let tracks = Self.historyTracks(in: try await accountRequest("Sign in to see your YouTube Music history.") {
            try await innerTube.browse("FEmusic_history", params: "oggECgIIAQ%3D%3D")
        })
        guard let section = Section.tracks("", tracks, mode: .section) else {
            throw YTMError(.notFound, String(localized: "Songs you play will show up here."))
        }
        // No count: the first page alone wouldn't be the whole history's.
        let header = PageHeader(label: String(localized: "Recently played"), title: String(localized: "History"))
        return Page(header: header, sections: [section])
    }

    /// `token` is the row's `historyToken`, YouTube has no undo
    @concurrent
    public func removeFromHistory(token: String) async throws {
        let reply = try await accountRequest("Sign in to change your history.") {
            try await innerTube.post("feedback", body: ["feedbackTokens": [token]])
        }
        guard Self.historyRemoved(reply) else { throw YTMError(.refused, String(localized: "YouTube kept the song in your history.")) }
    }

    /// One shelf per day, each row's menu holding its remove token
    static func historyTracks(in response: JSON) -> [Track] {
        Renderers.sectionList(in: response)["contents"].array.flatMap { section in
            section["musicShelfRenderer", "contents"].array.compactMap { item -> Track? in
                let row = item["musicResponsiveListItemRenderer"]
                guard var track = Renderers.track(row) else { return nil }
                // By icon as ytmusicapi does, items vary in order and wording
                let remove = row["menu", "menuRenderer", "items"].array.lazy.map { $0["menuServiceItemRenderer"] }
                    .first { $0["icon", "iconType"].string == "REMOVE_FROM_HISTORY" }
                track.historyToken = Self.historyToken(remove?["serviceEndpoint", "feedbackEndpoint", "feedbackToken"].string)
                return track
            }
        }
    }

    /// Only an explicit refusal counts, the reply carries little else
    static func historyRemoved(_ reply: JSON) -> Bool {
        !reply["feedbackResponses"].array.contains { $0["isProcessed"].bool == false }
    }

    /// Base64 of sane length only, as it goes into an edit
    static func historyToken(_ token: String?) -> String? {
        guard let token, (1...1_024).contains(token.utf8.count),
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=_-".contains($0)) })
        else { return nil }
        return token
    }
}
