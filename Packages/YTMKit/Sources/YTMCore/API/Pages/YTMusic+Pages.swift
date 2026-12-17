import Foundation

extension YTMusic {
    /// Library's lists as YouTube sorts them for `sorts`, which the phone sorts further
    @concurrent
    public func page(_ route: Route, sorts: [LibraryList: LibrarySort] = [:]) async throws -> Page {
        try await page(route, sorts: sorts, includePodcasts: true)
    }

    /// As `page(_:sorts:)`, skipping Library's podcasts shelf when hidden
    @concurrent
    public func page(
        _ route: Route, sorts: [LibraryList: LibrarySort] = [:], includePodcasts: Bool, reload: Bool = false,
        deferSearchShelves: Bool = false
    ) async throws -> Page {
        switch route {
        case .home: try await homePage(reload: reload)
        case .homeMood(let params): try await homePage(mood: params)
        case .explore: try await explorePage()
        case .library: try await libraryPage(sorts, includePodcasts: includePodcasts)
        case .history: try await historyPage()
        case .search(let query, nil): try await searchPage(query, reload: reload, onScroll: deferSearchShelves)
        case .search(let query, let kind?): try await searchPage(query, kind, reload: reload)
        case .album(let id): try await albumPage(id)
        case .playlist(let id): try await playlistPage(id)
        case .artist(let id) where Renderers.isUploadPage(id): try await uploadedArtistPage(id)
        case .artist(let id): try await artistPage(id)
        case .podcast(let id): try await podcastPage(id)
        case .genre(let params): try await genrePage(params: params)
        case .libraryPlaylists, .libraryAlbums, .libraryArtists, .librarySongs, .libraryPodcasts: try await libraryListPage(route, sorts)
        case .libraryUploads, .libraryUploadedAlbums, .libraryUploadedArtists: try await uploadsPage(route)
        case .browse(let id, let params): try await browsePage(id, params: params)
        case .newReleases: try await newReleasesPage()
        case .charts: try await chartsPage(reload: reload)
        case .moodsAndGenres: try await moodsAndGenresPage()
        case .downloads: throw YTMError(.notFound, String(localized: "Downloads are kept on the phone, not on YouTube."))
        case .replay: throw YTMError(.notFound, String(localized: "Replay is kept on the phone, not on YouTube."))
        case .releaseRadar: throw YTMError(.notFound, String(localized: "Release Radar is made on the phone, not on YouTube."))
        case .yourFiles: throw YTMError(.notFound, String(localized: "Your files are kept on the phone, not on YouTube."))
        case .folder: throw YTMError(.notFound, String(localized: "Folders are kept on the phone, not on YouTube."))
        case .localPlaylist: throw YTMError(.notFound, String(localized: "This playlist is kept on the phone, not on YouTube."))
        }
    }

    /// Leaves more set while there is another step, a failed step ends the page with what arrived except a search kind's,
    /// which stays to be asked again, and only cancellation throws, so a page left mid-load is never taken as whole
    @concurrent
    public func loadMore(_ page: Page) async throws -> Page {
        try await loadStep(page).page
    }

    /// As `loadMore`; not `whole` once a step failed, so the app keeps the page neither as Home nor as the whole
    /// playlist. A failed step that leaves more set changed nothing
    @concurrent
    public func loadStep(_ page: Page) async throws -> (page: Page, whole: Bool) {
        var page = page
        var whole = true
        switch page.more {
        case nil:
            break
        case .tracks(let token, var seen, let fetched, let followed)?:
            page.more = nil
            guard case .tracks(let list)? = page.sections.first else { return (page, whole) }
            let entries = page.header?.editable == true
            let hasUploads = list.tracks.contains(where: \.isUpload)
            let locale = innerTube.currentLocale()
            let before = seen.count
            guard let batch = try await playlistBatch(
                after: token, asOwner: true, entries: entries, includeDeleteMenu: hasUploads, locale: locale, seen: &seen
            ) else {
                return (page, false)
            }
            page = Renderers.addingBatch(
                batch, to: page, followed: followed.union([token]), seen: seen, newEntries: seen.count > before, fetched: fetched
            )
        case .searchShelves(let query)?:
            guard let shelves = try await remainingSearchShelves(query) else { return (page, false) }
            page.sections += shelves
            page.more = nil
        case .search(let token, let stepsLeft)?:
            guard !page.sections.isEmpty else {
                page.more = nil
                return (page, whole)
            }
            let locale = innerTube.currentLocale()
            let batch = try await nextBatch(
                token, endpoint: "search", authenticated: false, fieldMask: FieldMasks.searchContinuation, locale: locale
            )
            return Self.addingSearchBatch(batch, to: page, stepsLeft: stepsLeft, language: locale.hl)
        case .shelves(let token, let pagesLeft, var held)?:
            page.more = nil
            var next: String?
            var pagesRead = 1
            do {
                let shelves = try await homeShelves(token: token, pagesLeft: pagesLeft)
                held += shelves.sections
                next = shelves.next
                pagesRead = shelves.pages
            } catch {
                try Task.checkCancellation()
                whole = false
            }
            let done = next == nil || pagesLeft <= pagesRead
            page.sections += HomeFeed.release(&held, after: page.sections, done: done)
            if let next, !done, !HomeFeed.isComplete(page.sections) {
                page.more = .shelves(token: next, pagesLeft: pagesLeft - pagesRead, held: held)
            }
        case .moodShelves(let token, let pagesLeft)?:
            page.more = nil
            do {
                let step = try await moodShelves(token: token, pagesLeft: pagesLeft)
                page.sections += step.sections
                page.more = step.more
            } catch {
                try Task.checkCancellation()
                whole = false
            }
        }
        return (page, whole)
    }
}
