import Foundation

extension YTMusic {
    func browsePage(
        _ id: String, params: String?, authenticated: Bool = true, shownTitle: String? = nil
    ) async throws -> Page {
        let locale = innerTube.currentLocale()
        let response = try await innerTube.browse(
            id, params: params, authenticated: authenticated, fieldMask: FieldMasks.browsePage(authenticated: authenticated), locale: locale
        )
        let title = response["header"].onlyValue?.value["title"].text ?? ""
        let context = id.hasPrefix("MPAD") && !title.isEmpty
            ? ItemContext(artists: [ArtistRef(id: String(id.dropFirst(4)), name: title)], language: locale.hl)
            : ItemContext(language: locale.hl)
        let first = BrowseShelves(response, context: context)
        return try await complete(first, title: shownTitle ?? title, authenticated: authenticated, locale: locale)
    }

    func complete(_ first: BrowseShelves, title: String, authenticated: Bool, locale: ContentLocale) async throws -> Page {
        var sections = first.sections
        guard !sections.isEmpty else { throw YTMError(.notFound, String(localized: "There's nothing here.")) }
        if first.more.count == 1, let (index, token) = first.more.first {
            try await following(token: token, authenticated: authenticated, locale: locale) {
                sections[index].append($0, context: first.context)
            }
        } else if first.more.count > 1 {
            let context = first.context
            try await withThrowingTaskGroup(of: (Int, Section).self) { group in
                for (index, token) in first.more {
                    let initial = sections[index]
                    group.addTask {
                        var section = initial
                        try await self.following(token: token, authenticated: authenticated, locale: locale) {
                            section.append($0, context: context)
                        }
                        return (index, section)
                    }
                }
                for try await (index, section) in group {
                    sections[index] = section
                }
            }
        }
        return Page(header: title.isEmpty ? nil : PageHeader(title: title), sections: sections)
    }

    func following(
        token: String?, authenticated: Bool, whole: Bool = false, maxBatches: Int = YTMusic.maxBatches,
        fieldMask: String? = nil, locale: ContentLocale? = nil, _ take: ([JSON]) -> Void
    ) async throws {
        var token = token
        var seen = Set<String>()
        while let current = token, seen.count < maxBatches, seen.insert(current).inserted {
            guard let (batch, next) = try await nextBatch(
                current, authenticated: authenticated, whole: whole, fieldMask: fieldMask, locale: locale
            ) else { break }
            take(batch)
            token = next
        }
    }

    func nextBatch(
        _ token: String, endpoint: String = "browse", authenticated: Bool, whole: Bool = false,
        fieldMask: String? = nil, locale: ContentLocale? = nil
    ) async throws -> (items: [JSON], token: String?)? {
        let mask = fieldMask ?? (endpoint == "search" ? FieldMasks.searchContinuation : FieldMasks.nextBatch(authenticated: authenticated))
        do {
            return Renderers.continuationItems(in: try await sharedBatch(
                token, endpoint: endpoint, authenticated: authenticated, fieldMask: mask, locale: locale
            ))
        } catch {
            if whole { throw error }
            try Task.checkCancellation()
            return nil
        }
    }

    /// A scrolling playlist and the player can share a batch in flight,
    /// each still filters its own rows and a later visit asks afresh
    func sharedBatch(
        _ token: String, endpoint: String = "browse", authenticated: Bool, fieldMask: String, locale: ContentLocale?
    ) async throws -> JSON {
        let cache = apiCache
        let locale = locale ?? innerTube.currentLocale()
        let identity = authenticated ? await auth.identity : nil
        let key = APICache.Batch(token: token, endpoint: endpoint, mask: fieldMask, locale: locale, identity: identity)
        return try await cache.batches.value(for: key) { [innerTube] in
            try await innerTube.continuation(
                token, endpoint: endpoint, authenticated: authenticated, fieldMask: fieldMask, locale: locale, identity: identity
            )
        }
    }

    /// So a list that never ends can't hold the page.
    private static let maxBatches = 20
}

/// Home needs only the first shelves, opening Charts can follow their links later
struct BrowseShelves: Sendable {
    let context: ItemContext
    private(set) var sections: [Section] = []
    private(set) var more: [(Int, String)] = []

    init(_ response: JSON, context: ItemContext) {
        self.context = context
        for wrapped in Renderers.sectionList(in: response)["contents"].elements {
            guard let section = Renderers.section(wrapped, context: context) else { continue }
            if let list = wrapped.onlyValue?.value, let token = Renderers.continuation(list) {
                more.append((sections.count, token))
            }
            sections.append(section)
        }
    }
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
