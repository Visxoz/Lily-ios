import Foundation
import os
import YTMCore
import YTMPlayback

extension AppModel {
    /// Leaving a screen doesn't throw away the batch it asked for
    func fetchMore(of page: Page, for route: Route, firstVersion: UInt64?) async throws -> (page: Page, whole: Bool)? {
        let generation = pageGeneration
        let step = try await Task {
            try await self.advance(page, for: route, firstVersion: firstVersion, generation: generation, onScreen: true)
        }.value
        if !step.whole { Self.pageLog.warning("could not load more of the page") }
        // The same search token can be tried again when the reader scrolls back
        return step.whole || step.page.more == nil ? step : nil
    }

    /// The queue can stop reading as soon as it's replaced
    func playlistStep(for route: Route, firstVersion: UInt64?) -> PlayerController.PlaylistStep {
        let generation = pageGeneration
        return { [weak self] page in
            guard let self else { throw CancellationError() }
            return try await self.advance(page, for: route, firstVersion: firstVersion, generation: generation, onScreen: false)
        }
    }

    /// A save or subscription may have landed while we were waiting
    private func storeBatch(_ page: Page, for route: Route, over kept: CachedPage) {
        let fresh = page.keepingLibraryState(of: kept.page)
        pageCache[route]?.page = fresh
        pageCache[route]?.version = nextPageVersion()
        saveIfWhole(fresh, for: route)
    }

    private func advance(
        _ page: Page, for route: Route, firstVersion: UInt64?, generation: Int, onScreen: Bool
    ) async throws -> (page: Page, whole: Bool) {
        try Task.checkCancellation()
        guard generation == pageGeneration else { throw CancellationError() }
        // A different screen or the queue may already have read several batches
        func ahead() -> Page? {
            guard let entry = pageCache[route] else { return nil }
            if entry.firstVersion != firstVersion { return onScreen ? entry.page : nil }
            guard case .tracks(let token, _, _, _)? = page.more, entry.isFresh(for: route) else { return nil }
            switch entry.page.more {
            case nil: return entry.page
            case .tracks(_, _, _, let followed)? where followed.contains(token): return entry.page
            default: return nil
            }
        }

        if let latest = ahead() { return (latest, true) }
        let version = pageCache[route]?.version
        let step = try await api.loadStep(page)
        try Task.checkCancellation()
        guard generation == pageGeneration else { throw CancellationError() }
        guard let kept = pageCache[route] else { return step }
        // An expired page may already be further along than this reader
        guard kept.firstVersion == firstVersion, kept.version == version, kept.page.more == page.more else {
            if let latest = ahead() { return (latest, true) }
            return step
        }
        if step.whole {
            storeBatch(step.page, for: route, over: kept)
        } else if onScreen, step.page.more == nil {
            // Leave a failed queue read for the screen to retry, drop a page shown cut short
            pageCache[route] = nil
        }
        return step
    }
}
