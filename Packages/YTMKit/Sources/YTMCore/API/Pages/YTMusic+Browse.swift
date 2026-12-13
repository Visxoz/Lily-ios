import Foundation

extension YTMusic {
    func browsePage(
        _ id: String, params: String?, formData: [String: Any]? = nil,
        authenticated: Bool = true, shownTitle: String? = nil, locale: ContentLocale? = nil
    ) async throws -> Page {
        let locale = locale ?? innerTube.currentLocale()
        let response = try await innerTube.browse(
            id, params: params, formData: formData, authenticated: authenticated,
            fieldMask: FieldMasks.browsePage(authenticated: authenticated), locale: locale
        )
        let title = response["header"].onlyValue?.value["title"].text ?? ""
        let context = id.hasPrefix("MPAD") && !title.isEmpty
            ? ItemContext(artists: [ArtistRef(id: String(id.dropFirst(4)), name: title)], language: locale.hl)
            : ItemContext(language: locale.hl)
        var sections: [Section] = []
        for wrapped in Renderers.sectionList(in: response)["contents"].array {
            guard var section = Renderers.section(wrapped, context: context) else { continue }
            if let list = wrapped.onlyValue?.value {
                try await following(list, authenticated: authenticated, locale: locale) { section.append($0, context: context) }
            }
            sections.append(section)
        }
        guard !sections.isEmpty else { throw YTMError(.notFound, String(localized: "There's nothing here.")) }
        let shown = shownTitle ?? title
        return Page(header: shown.isEmpty ? nil : PageHeader(title: shown), sections: sections)
    }

    func following(
        _ list: JSON, authenticated: Bool, whole: Bool = false, maxBatches: Int = YTMusic.maxBatches,
        fieldMask: String? = nil, locale: ContentLocale? = nil, _ take: ([JSON]) -> Void
    ) async throws {
        var token = Renderers.continuation(list)
        var batches = 0
        while let current = token, batches < maxBatches {
            guard let (batch, next) = try await nextBatch(
                current, authenticated: authenticated, whole: whole, fieldMask: fieldMask, locale: locale
            ) else { break }
            take(batch)
            token = next
            batches += 1
        }
    }

    func nextBatch(
        _ token: String, endpoint: String = "browse", authenticated: Bool, whole: Bool = false,
        fieldMask: String? = nil, locale: ContentLocale? = nil
    ) async throws -> (items: [JSON], token: String?)? {
        let mask = fieldMask ?? (endpoint == "search" ? FieldMasks.searchContinuation : FieldMasks.nextBatch(authenticated: authenticated))
        do {
            return Renderers.continuationItems(in: try await innerTube.continuation(
                token, endpoint: endpoint, authenticated: authenticated, fieldMask: mask, locale: locale
            ))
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
    /// Search pages repeat items YouTube already sent, so `unique` adds only unseen ids, false when nothing went in.
    @discardableResult
    mutating func append(_ items: [JSON], context: ItemContext, unique: Bool = false) -> Bool {
        guard !items.isEmpty else { return false }
        switch self {
        case .tracks(var section):
            let added = Self.add(Renderers.tracks(items, context: context), to: &section.tracks, unique: unique)
            self = .tracks(section)
            return added
        case .cards(var section):
            let added = Self.add(Renderers.cards(items, context: context), to: &section.cards, unique: unique)
            self = .cards(section)
            return added
        }
    }

    private static func add<Item: Identifiable>(_ new: [Item], to list: inout [Item], unique: Bool) -> Bool {
        let count = list.count
        if unique {
            var seen = Set<Item.ID>(minimumCapacity: list.count + new.count)
            for item in list { seen.insert(item.id) }
            for item in new where seen.insert(item.id).inserted { list.append(item) }
        } else {
            list += new
        }
        return list.count > count
    }
}
