import Foundation
import UIKit
import YTMCore

extension AppModel {
    /// Earlier builds' Home key, now for every saved page, so Home saved by them in the same locale still serves
    private nonisolated static let savedPagesLocaleKey = "Lily.homeCacheLocale"
    private nonisolated static let savedPagesLangKey = "Lily.homeCacheLang"
    private nonisolated static let savedPagesRegionKey = "Lily.homeCacheRegion"

    /// Stands in while YouTube keeps refusing the feed, read off the main actor, nil signed out
    func homeStandIn() async -> Page? {
        guard isSignedIn else { return nil }
        return await api.homeStandIn()
    }

    /// Last run's Library with its real save time, served without hitting the wire while fresh
    func seedLibrary() async {
        let generation = pageGeneration
        async let savedPage = api.savedLibrary()
        async let modified = offMain { FileStore.shared.modifiedAt(.library) ?? .distantPast }
        let (page, fetchedAt) = await (savedPage, modified)
        guard let page, generation == pageGeneration, pageCache[.library] == nil else { return }
        admit(page, for: .library, fetchedAt: fetchedAt)
    }

    /// The saved page with its real save time, served without hitting the wire while fresh
    func seedSaved(_ route: Route) async {
        // Offline a download shows the phone's page instead, listing only what plays
        guard api.pages.keeps(route), player.downloads.online != false || player.downloads.page(for: route) == nil else { return }
        let generation = pageGeneration
        let edits = pageEdits[route]
        guard let saved = await api.pages.loadTimed(route), generation == pageGeneration, keptPage(route) == nil,
              edits == pageEdits[route]
        else { return }
        var stripped = route.isUpload
        if !stripped, isSignedIn, case .playlist(let id) = route, id.hasPrefix("PL"), saved.page.header?.saved == nil {
            stripped = true
        }
        // Stripped disk copies lack edit and delete tokens, so admit them expired to refresh live
        admit(saved.page, for: route, fetchedAt: stripped ? .distantPast : saved.fetchedAt)
    }

    /// Launch and the first visit share the same load, even if another tab opened first.
    func loadHome() async throws -> (page: Page, savedAt: Date?) {
        try await GoogleAuth.waitForUnlock()
        let signedIn = await api.auth.isSignedIn
        let cached = if signedIn {
            await Self.freshSavedHome()
        } else {
            await api.savedPublicHome(maxAge: Self.freshFor(.home))
        }
        try Task.checkCancellation()
        if let cached { return (cached.page, cached.fetchedAt) }
        let warming = !player.savingPower && UIApplication.shared.applicationState != .background
            ? Task { await YTMusic.preconnect(signedIn: signedIn) }
            : nil
        defer { warming?.cancel() }
        return (try await api.page(.home), nil)
    }

    /// Returns disk-cached Home when within its TTL and matching the current locale, avoiding a launch network request
    @concurrent
    private static func freshSavedHome() async -> (page: Page, fetchedAt: Date)? {
        guard let modified = FileStore.shared.modifiedAt(.home) else { return nil }
        let age = Date.now.timeIntervalSince(modified)
        guard age >= 0, age < freshFor(.home) else { return nil }
        let defaults = UserDefaults.standard
        let current = pagesLocale(language: defaults.string(forKey: savedPagesLangKey), region: defaults.string(forKey: savedPagesRegionKey))
        guard defaults.string(forKey: savedPagesLocaleKey) == current else { return nil }
        guard let saved = FileStore.shared.load(Page.self, from: .home), !saved.sections.isEmpty, saved.more == nil else { return nil }
        return (saved, modified)
    }

    /// Drops the pages saved in another locale, as after a device language change between launches, answering whether
    /// it did, with none recorded yet the locale is only recorded
    func dropSavedPagesOfOtherLocale(language: String?, region: String?) -> Bool {
        let defaults = UserDefaults.standard
        let current = Self.pagesLocale(language: language, region: region)
        let saved = defaults.string(forKey: Self.savedPagesLocaleKey)
        if defaults.string(forKey: Self.savedPagesLangKey) != language
            || defaults.string(forKey: Self.savedPagesRegionKey) != region {
            defaults.set(language, forKey: Self.savedPagesLangKey)
            defaults.set(region, forKey: Self.savedPagesRegionKey)
        }
        guard saved != current else { return false }
        if saved != nil { api.forgetSavedContentPages() }
        // After the removals are queued, UserDefaults saves lazily, so a kill between them leaves the old key
        defaults.set(current, forKey: Self.savedPagesLocaleKey)
        return saved != nil
    }

    /// The language YouTube is asked in, the device's without one chosen, and the region chosen
    private nonisolated static func pagesLocale(language: String?, region: String?) -> String {
        let lang = language ?? Bundle.main.preferredLocalizations.first ?? "en"
        return "\(lang)|\(region ?? "")"
    }

    /// Whole only, a first batch would later stand in as a shorter page
    func saveIfWhole(_ page: Page, for route: Route) {
        guard page.more == nil else { return }
        indexPlaylists(page, for: route)
        if AppModel.playlistPages.contains(route) { offerPlaylistsToSiri() }
        if route != .home {
            // When its first batch was fetched, as a page completed by scrolling is no newer
            api.pages.save(page, for: route, fetchedAt: pageCache[route]?.fetchedAt ?? .now)
        } else if isSignedIn {
            api.saveHome(page)
        }
    }
}
