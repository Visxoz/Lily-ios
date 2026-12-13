import CryptoKit
import Foundation
import os

/// Whole pages kept in Caches to open at once and offline, the oldest going past `limit`, one serial queue ordering reads after writes
public final class PageStore: Sendable {
    public static let shared = PageStore(directory: URL.cachesDirectory.appending(path: "pages", directoryHint: .isDirectory))
    static let limit = 200

    private struct SavedPage: Codable, Sendable {
        let fetchedAt: Date
        let page: Page
    }

    private let directory: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "Lily.PageStore", qos: .utility)
    private static let log = Logger(subsystem: "Lily", category: "PageStore")

    /// `directory` is created on the first save
    init(directory: URL, limit: Int = PageStore.limit) {
        self.directory = directory
        self.limit = limit
    }

    /// Marks the page as opened, returning the page and when it was saved (`.distantPast` for legacy files)
    @concurrent
    public func loadTimed(_ route: Route) async -> (page: Page, fetchedAt: Date)? {
        guard let url = url(route) else { return nil }
        let data = await withCheckedContinuation { (read: CheckedContinuation<Data?, Never>) in
            queue.async {
                let data = try? Data(contentsOf: url)
                if data != nil { url.touch() }
                read.resume(returning: data)
            }
        }
        guard let data else { return nil }
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(SavedPage.self, from: data) {
            return (saved.page, saved.fetchedAt)
        }
        do {
            return (try decoder.decode(Page.self, from: data), .distantPast)
        } catch {
            Self.log.error("A saved page could not be read: \(error.localizedDescription, privacy: .public)")
            remove(route)
            return nil
        }
    }

    /// Whole pages only, a long playlist's first batch would stand in as a shorter one. `fetchedAt` is the copy's own,
    /// so an edit saved later never renews it
    public func save(_ page: Page, for route: Route, fetchedAt: Date = .now) {
        guard page.more == nil, let url = url(route) else { return }
        let envelope = SavedPage(fetchedAt: fetchedAt, page: page.kept)
        queue.async { [directory, limit] in
            // Only a new file can take the folder past the limit
            let added = !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            let data: Data
            do {
                data = try JSONEncoder().encode(envelope)
            } catch {
                Self.log.error("A page could not be saved: \(error.localizedDescription, privacy: .public)")
                return
            }
            guard url.save(data, log: Self.log) else { return }
            if added { FileStore.trimDirectory(directory, keeping: limit) }
        }
    }

    public func remove(_ route: Route) {
        guard let url = url(route) else { return }
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Without touching the disk
    public func keeps(_ route: Route) -> Bool {
        url(route) != nil
    }

    /// On the queue, so a save already asked for can't bring a page back
    public func removeAll() {
        queue.async { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    /// After queued saves and removals
    @concurrent
    public func bytes() async -> Int64 {
        await withCheckedContinuation { (sized: CheckedContinuation<Int64, Never>) in
            queue.async { [directory] in sized.resume(returning: directory.folderBytes()) }
        }
    }

    /// Nil for other pages or a non-YouTube ID, so none reaches outside the folder
    func url(_ route: Route) -> URL? {
        guard let name = Self.fileName(for: route) else { return nil }
        return directory.appending(path: name, directoryHint: .notDirectory)
    }

    private static func fileName(for route: Route) -> String? {
        if let (kind, id) = route.cardID {
            guard !id.isEmpty, id.isYouTubeIDText else { return nil }
            return "\(kind.rawValue)-\(id).json"
        }
        switch route {
        case .explore: return "explore.json"
        case .charts: return "charts.json"
        case .newReleases: return "new-releases.json"
        case .moodsAndGenres: return "moods-and-genres.json"
        case .genre(let params):
            guard !params.isEmpty else { return nil }
            return "genre-\(SHA256.hash(data: Data(params.utf8)).hex.prefix(32)).json"
        case .libraryPlaylists: return "library-playlists.json"
        case .libraryAlbums: return "library-albums.json"
        case .libraryArtists: return "library-artists.json"
        case .librarySongs: return "library-songs.json"
        case .libraryPodcasts: return "library-podcasts.json"
        default: return nil
        }
    }
}

extension Page {
    /// As its file reads back, an own playlist as anyone's since its entry IDs aren't saved
    public var kept: Page {
        var page = self
        if page.header?.editable == true { page.header?.saved = nil }
        page.header?.editable = nil
        for (index, section) in sections.enumerated() {
            // Most pages carry neither, so copy nothing
            guard case .tracks(var list) = section,
                  list.tracks.contains(where: { $0.setVideoId != nil || $0.historyToken != nil || $0.uploadEntity != nil })
            else { continue }
            for track in list.tracks.indices {
                list.tracks[track].setVideoId = nil
                list.tracks[track].historyToken = nil
                list.tracks[track].uploadEntity = nil
            }
            page.sections[index] = .tracks(list)
        }
        return page
    }
}
