import Foundation

extension YTMusic {
    /// A "More" page, each list followed to its end. Asked as the account, since Home's shelves are its own.
    /// `shownTitle` replaces YouTube's English one
    func browsePage(_ id: String, params: String?, shownTitle: String? = nil) async throws -> Page {
        let response = try await innerTube.browse(id, params: params)
        let title = response["header"].onlyValue?.value["title"].text ?? ""
        // A discography's tiles say only "Album • 2021"; the page is the artist's.
        let context = id.hasPrefix("MPAD") && !title.isEmpty
            ? ItemContext(artists: [ArtistRef(id: String(id.dropFirst(4)), name: title)])
            : ItemContext()
        var sections: [Section] = []
        for wrapped in Renderers.sectionList(in: response)["contents"].array {
            guard var section = Renderers.section(wrapped, context: context) else { continue }
            if let list = wrapped.onlyValue?.value {
                try await following(list, authenticated: true) { section.append($0, context: context) }
            }
            sections.append(section)
        }
        guard !sections.isEmpty else { throw YTMError(.notFound, String(localized: "There's nothing here.")) }
        let shown = shownTitle ?? title
        return Page(header: shown.isEmpty ? nil : PageHeader(title: shown), sections: sections)
    }

    /// Hands `take` each batch after the list's first as it arrives, so its JSON is freed before the next is asked
    /// for; a failed batch ends it, unless `whole`, when it throws instead.
    func following(_ list: JSON, authenticated: Bool, whole: Bool = false, _ take: ([JSON]) -> Void) async throws {
        var token = Renderers.continuation(list)
        var batches = 0
        while let current = token, batches < Self.maxBatches {
            guard let (batch, next) = try await nextBatch(current, authenticated: authenticated, whole: whole) else { break }
            take(batch)
            token = next
            batches += 1
        }
    }

    /// Nil when the batch failed; only cancellation throws, or any failure when `whole`.
    func nextBatch(
        _ token: String, endpoint: String = "browse", authenticated: Bool, whole: Bool = false
    ) async throws -> (items: [JSON], token: String?)? {
        do {
            return Renderers.continuationItems(in: try await innerTube.continuation(token, endpoint: endpoint, authenticated: authenticated))
        } catch {
            if whole { throw error }
            try Task.checkCancellation()
            return nil
        }
    }

    /// So a list that never ends can't hold the page.
    private static let maxBatches = 20
}

extension Section {
    mutating func append(_ items: [JSON], context: ItemContext) {
        guard !items.isEmpty else { return }
        switch self {
        case .tracks(var section):
            section.tracks += Renderers.tracks(items, context: context)
            self = .tracks(section)
        case .cards(var section):
            section.cards += Renderers.cards(items, context: context)
            self = .cards(section)
        }
    }
}
