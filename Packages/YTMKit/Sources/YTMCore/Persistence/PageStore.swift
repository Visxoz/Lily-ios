import CryptoKit
import Foundation
import os
import Synchronization

/// Whole pages kept in Caches to open at once and offline, the oldest going past `limit`, one serial queue ordering reads after writes
public final class PageStore: Sendable {
    public static let shared = PageStore(
        directory: URL.cachesDirectory.appending(path: "pages", directoryHint: .isDirectory), moods: .shared
    )
    static let limit = 200

    private struct SavedPage: Codable, Sendable {
        let fetchedAt: Date
        let page: Page
    }

    private struct Tickets {
        var generation: UInt64 = 0
        var byFile: [String: UInt64] = [:]
    }

    let moods: MoodsCache?
    private let directory: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "Lily.PageStore", qos: .utility)
    /// Skips overtaken saves and drops pending encodes once removed or cleared
    private let tickets = Mutex(Tickets())
    /// Queue-isolated encoder, only touched on `queue`
    private let encoder = JSONEncoder()
    private static let log = Logger(subsystem: "Lily", category: "PageStore")

    /// `directory` is created on the first save
    init(directory: URL, limit: Int = PageStore.limit, moods: MoodsCache? = nil) {
        self.moods = moods
        self.directory = directory
        self.limit = limit
    }

    /// Marks the page as opened, returning the page and when it was saved (`.distantPast` for legacy files)
    @concurrent
    public func loadTimed(_ route: Route) async -> (page: Page, fetchedAt: Date)? {
        guard let url = url(route) else { return nil }
        return await loadTimed(from: url)
    }

    private struct HeaderThumbnailProbe: Decodable {
        struct Header: Decodable {
            let thumbnail: String?
        }

        struct WrappedPage: Decodable {
            let header: Header?
        }

        let page: WrappedPage?
        let header: Header?
    }

    /// Reads only the header thumbnail from a saved page without touching its LRU date or decoding shelves
    @concurrent
    func cachedHeaderThumbnail(for route: Route) async -> String? {
        guard !Task.isCancelled, let url = url(route) else { return nil }
        let data = await withCheckedContinuation { (read: CheckedContinuation<Data?, Never>) in
            queue.async(qos: .userInitiated, flags: .enforceQoS) {
                read.resume(returning: try? Data(contentsOf: url))
            }
        }
        guard !Task.isCancelled, let data, let json = PageData.unpack(data),
              let probe = try? JSONDecoder().decode(HeaderThumbnailProbe.self, from: json)
        else { return nil }
        return probe.page?.header?.thumbnail ?? probe.header?.thumbnail
    }

    /// The public charts have their own file. A personal feed never goes in here.
    private static func publicHomeName(_ locale: ContentLocale) -> String {
        "public-home-\(InnerTube.appLanguage)-\(locale.hl)-\(locale.gl ?? "auto").json"
    }

    func publicHome(for locale: ContentLocale, maxAge: TimeInterval, now: Date = .now) async -> (page: Page, fetchedAt: Date)? {
        let url = directory.appending(path: Self.publicHomeName(locale), directoryHint: .notDirectory)
        guard let saved = await loadTimed(from: url), !saved.page.sections.isEmpty else { return nil }
        let age = now.timeIntervalSince(saved.fetchedAt)
        return age >= 0 && age < maxAge ? saved : nil
    }

    func savePublicHome(_ page: Page, for locale: ContentLocale, fetchedAt: Date = .now) {
        save(page, as: Self.publicHomeName(locale), fetchedAt: fetchedAt)
    }

    private func loadTimed(from url: URL) async -> (page: Page, fetchedAt: Date)? {
        guard !Task.isCancelled else { return nil }
        let data = await withCheckedContinuation { (read: CheckedContinuation<Data?, Never>) in
            // A screen or a Play tap is waiting. Leave saves and trimming at utility priority.
            queue.async(qos: .userInitiated, flags: .enforceQoS) {
                let data = try? Data(contentsOf: url)
                if data != nil { url.touch() }
                read.resume(returning: data)
            }
        }
        guard !Task.isCancelled, let data else { return nil }
        do {
            guard let json = PageData.unpack(data) else { throw CocoaError(.fileReadCorruptFile) }
            let decoder = JSONDecoder()
            if let saved = try? decoder.decode(SavedPage.self, from: json) {
                return (saved.page, saved.fetchedAt)
            }
            return (try decoder.decode(Page.self, from: json), .distantPast)
        } catch {
            Self.log.error("A saved page could not be read: \(error.localizedDescription, privacy: .private)")
            queue.async {
                // A new save may have landed while decoding the bad copy
                if (try? Data(contentsOf: url)) == data { try? FileManager.default.removeItem(at: url) }
            }
            return nil
        }
    }

    /// Whole pages only, a long playlist's first batch would stand in as a shorter one. `fetchedAt` is the copy's own,
    /// so an edit saved later never renews it
    public func save(_ page: Page, for route: Route, fetchedAt: Date = .now) {
        guard let name = Self.fileName(for: route) else { return }
        save(page, as: name, fetchedAt: fetchedAt)
    }

    private func save(_ page: Page, as name: String, fetchedAt: Date) {
        guard page.more == nil else { return }
        let url = directory.appending(path: name, directoryHint: .notDirectory)
        let (generation, ticket) = nextTicket(for: name)
        queue.async { [directory, limit] in
            defer { self.finishTicket(ticket, generation: generation, for: name) }
            guard self.isLatest(ticket, generation: generation, for: name) else { return }
            // Only a new file can take the folder past the limit
            let added = !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            let data: Data
            do {
                // Track.CodingKeys already drops edit tokens, so the rows can share their original storage
                let envelope = SavedPage(fetchedAt: fetchedAt, page: page.readOnly)
                data = try self.encoder.encode(envelope)
            } catch {
                Self.log.error("A page could not be saved: \(error.localizedDescription, privacy: .private)")
                return
            }
            guard self.isLatest(ticket, generation: generation, for: name),
                  url.save(PageData.pack(data), log: Self.log) else { return }
            if added { FileStore.trimDirectory(directory, keeping: limit) }
        }
    }

    public func remove(_ route: Route) {
        guard let name = Self.fileName(for: route) else { return }
        let (generation, ticket) = nextTicket(for: name)
        let url = directory.appending(path: name, directoryHint: .notDirectory)
        queue.async {
            defer { self.finishTicket(ticket, generation: generation, for: name) }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Without touching the disk
    public func keeps(_ route: Route) -> Bool {
        url(route) != nil
    }

    /// On the queue, so a save already asked for can't bring a page back
    public func removeAll() {
        tickets.withLock { state in
            state.generation += 1
            state.byFile.removeAll(keepingCapacity: false)
        }
        queue.async { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    private func nextTicket(for name: String) -> (generation: UInt64, ticket: UInt64) {
        tickets.withLock { state in
            let next = state.byFile[name, default: 0] + 1
            state.byFile[name] = next
            return (state.generation, next)
        }
    }

    private func isLatest(_ ticket: UInt64, generation: UInt64, for name: String) -> Bool {
        tickets.withLock { $0.generation == generation && $0.byFile[name] == ticket }
    }

    private func finishTicket(_ ticket: UInt64, generation: UInt64, for name: String) {
        tickets.withLock { state in
            if state.generation == generation, state.byFile[name] == ticket {
                state.byFile.removeValue(forKey: name)
            }
        }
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
        case .history: return "history.json"
        default: return nil
        }
    }
}

extension Page {
    fileprivate var readOnly: Page {
        var page = self
        if page.header?.editable == true { page.header?.saved = nil }
        page.header?.editable = nil
        return page
    }

    /// As its file reads back, an own playlist as anyone's since its entry IDs aren't saved
    public var kept: Page {
        var page = readOnly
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
