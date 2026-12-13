import Foundation

extension YTMusic {
    @concurrent
    func historyPage() async throws -> Page {
        let locale = innerTube.currentLocale()
        let tracks = Self.historyTracks(in: try await accountRequest("Sign in to see your YouTube Music history.") {
            try await innerTube.browse("FEmusic_history", params: "oggECgIIAQ%3D%3D", fieldMask: FieldMasks.history, locale: locale)
        }, language: locale.hl)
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
        try await feedback(token, "Sign in to change your history.", refused: String(localized: "YouTube kept the song in your history."))
    }

    static func historyTracks(in response: JSON, language: String = InnerTube.english) -> [Track] {
        let context = ItemContext(language: language)
        return Renderers.sectionList(in: response)["contents"].array.flatMap { section in
            section["musicShelfRenderer", "contents"].array.compactMap { item -> Track? in
                let row = item["musicResponsiveListItemRenderer"]
                guard var track = Renderers.track(row, context: context) else { return nil }
                let remove = row["menu", "menuRenderer", "items"].array.lazy.map { $0["menuServiceItemRenderer"] }
                    .first { $0["icon", "iconType"].string == "REMOVE_FROM_HISTORY" }
                track.historyToken = Self.feedbackToken(remove?["serviceEndpoint", "feedbackEndpoint", "feedbackToken"].string)
                return track
            }
        }
    }

    /// Sends one of YouTube's feedback tokens, throwing `refused` should it decline
    func feedback(_ token: String, _ signIn: LocalizedStringResource, refused: String) async throws {
        let reply = try await accountRequest(signIn) {
            try await innerTube.post("feedback", body: ["feedbackTokens": [token]], fieldMask: FieldMasks.feedbackResponse)
        }
        guard Self.feedbackProcessed(reply) else { throw YTMError(.refused, refused) }
    }

    /// Only an explicit refusal counts, the reply carries little else
    static func feedbackProcessed(_ reply: JSON) -> Bool {
        !reply["feedbackResponses"].array.contains { $0["isProcessed"].bool == false }
    }

    /// Base64 of sane length only, as it goes into an edit
    static func feedbackToken(_ token: String?) -> String? {
        guard let token, (1...1_024).contains(token.utf8.count),
              token.utf8.allSatisfy({ b in
                  (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
                      || b == UInt8(ascii: "+") || b == UInt8(ascii: "/") || b == UInt8(ascii: "=")
                      || b == UInt8(ascii: "_") || b == UInt8(ascii: "-")
              })
        else { return nil }
        return token
    }
}
