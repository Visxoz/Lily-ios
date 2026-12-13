import Foundation

extension Renderers {
    /// A wrapped shelf as one section, a track list played as `mode` if it has songs, else cards laid out as `layout`
    /// or by its kind, nil when empty.
    static func section(
        _ wrapped: JSON, context: ItemContext = ItemContext(), mode: QueueMode = .section, layout: CardLayout? = nil
    ) -> Section? {
        guard let (key, shelf) = wrapped.onlyValue else { return nil }
        let title: String
        let items: JSON.Elements
        var more: Route?
        var shelfLayout = CardLayout.carousel
        switch key {
        case "musicCarouselShelfRenderer", "musicImmersiveCarouselShelfRenderer":
            let header = shelf["header"].onlyValue?.value ?? .missing
            title = header["title"].text ?? ""
            items = shelf["contents"].elements
            let button = header["moreContentButton", "buttonRenderer", "navigationEndpoint"]
            more = route(button.exists ? button : header["title", "runs"][0]["navigationEndpoint"])
        case "musicShelfRenderer", "musicPlaylistShelfRenderer":
            title = shelf["title"].text ?? ""
            items = shelf["contents"].elements
            more = route(shelf["bottomEndpoint"])
        case "gridRenderer":
            title = shelf["header", "gridHeaderRenderer", "title"].text ?? ""
            items = shelf["items"].elements
            shelfLayout = .grid
        case "musicCardShelfRenderer":
            return topResultCard(shelf, context: context).flatMap { .cards(String(localized: "Top result"), [$0], layout: .top) }
        default:
            return nil
        }

        var tracks: [Track] = []
        var cards: [Card] = []
        for item in items {
            switch Renderers.item(item, context: context) {
            case .track(let track)?: tracks.append(track)
            case .card(let card)?: cards.append(card)
            case nil: break
            }
        }
        if !tracks.isEmpty {
            return .tracks(title, tracks, mode: mode, numbered: context.album != nil, more: more)
        }
        let chips = cards.allSatisfy { $0.kind == .genre }
        return .cards(title, cards, layout: layout ?? (chips ? .chips : shelfLayout), more: more)
    }

    static func sections(
        _ sectionList: JSON, context: ItemContext = ItemContext(), mode: QueueMode = .section, layout: CardLayout? = nil
    ) -> [Section] {
        sectionList["contents"].elements.compactMap { section($0, context: context, mode: mode, layout: layout) }
    }

    /// A browse or search response's section list, whichever layout it came in.
    static func sectionList(in response: JSON) -> JSON {
        let contents = response["contents"]
        // The selected tab, else the first, as a library search answers with several
        func tab(_ renderer: JSON) -> JSON {
            let tabs = renderer["tabs"].elements
            guard !tabs.isEmpty else { return .missing }
            let picked = tabs.first { $0["tabRenderer", "selected"].bool == true } ?? tabs[0]
            return picked["tabRenderer", "content", "sectionListRenderer"]
        }
        let single = tab(contents["singleColumnBrowseResultsRenderer"])
        if single.exists { return single }
        let twoColumn = contents["twoColumnBrowseResultsRenderer", "secondaryContents", "sectionListRenderer"]
        if twoColumn.exists { return twoColumn }
        let search = tab(contents["tabbedSearchResultsRenderer"])
        if search.exists { return search }
        let continuation = response["continuationContents", "sectionListContinuation"]
        return continuation.exists ? continuation : .missing
    }

    /// The next-page token of a shelf, grid or section list's unwrapped body.
    static func continuation(_ renderer: JSON) -> String? {
        let data = renderer["continuations"][0].first("nextContinuationData", "nextRadioContinuationData")
        if let token = data["continuation"].string, !token.isEmpty { return token }
        return trailingToken(renderer.first("contents", "items"))
    }

    static func continuationItems(in response: JSON) -> (items: [JSON], token: String?) {
        if let (_, renderer) = response["continuationContents"].onlyValue {
            return (renderer.first("contents", "items").array, continuation(renderer))
        }
        let items = response["onResponseReceivedActions"].array.lazy
            .map { $0["appendContinuationItemsAction", "continuationItems"] }
            .first { $0.exists } ?? .missing
        return (items.array, trailingToken(items))
    }

    private static func trailingToken(_ items: JSON) -> String? {
        token(items.last["continuationItemRenderer", "continuationEndpoint"])
    }
}
