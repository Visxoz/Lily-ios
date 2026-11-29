import Foundation
import os

/// Album, playlist and artist pages as they last loaded whole, so they open at once and offline, kept in Caches, which
/// iOS may clear and backups leave out, those opened longest ago going first past `limit`, and with one serial queue
/// keeping reads and writes in order so one asked for after `removeAll` comes after it
public final class PageStore: Sendable {
    public static let shared = PageStore(directory: URL.cachesDirectory.appending(path: "pages", directoryHint: .isDirectory))
    static let limit = 200

    private let directory: URL
    private let limit: Int
    private let queue = DispatchQueue(label: "Lily.PageStore", qos: .utility)
    private static let log = Logger(subsystem: "Lily", category: "PageStore")

    /// `directory` is created on the first save
    init(directory: URL, limit: Int = PageStore.limit) {
        self.directory = directory
        self.limit = limit
    }

    /// Marks the page as opened, for the limit's order
    @concurrent
    public func load(_ route: Route) async -> Page? {
        guard let url = url(route) else { return nil }
        let data = queue.sync { () -> Data? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path(percentEncoded: false))
            return data
        }
        guard let data else { return nil }
        do {
            return try JSONDecoder().decode(Page.self, from: data)
        } catch {
            Self.log.error("A saved page could not be read: \(error.localizedDescription, privacy: .public)")
            remove(route)
            return nil
        }
    }

    /// Only a whole page, as a long playlist's first batch would later stand in as a shorter one, and an own playlist
    /// is kept as anyone's without Save to library, since the entry IDs its edits take are never saved
    public func save(_ page: Page, for route: Route) {
        guard page.more == nil, let url = url(route) else { return }
        queue.async { [directory, limit] in
            var page = page
            if page.header?.editable == true { page.header?.saved = nil }
            page.header?.editable = nil
            // Only a new file can take the folder past the limit
            let added = !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(page).write(to: url, options: .atomic)
            } catch {
                Self.log.error("A page could not be saved: \(error.localizedDescription, privacy: .public)")
                return
            }
            if added { Self.trim(directory, to: limit) }
        }
    }

    public func remove(_ route: Route) {
        guard let url = url(route) else { return }
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Whether the route's page is one kept here, without touching the disk
    public func keeps(_ route: Route) -> Bool {
        url(route) != nil
    }

    func removeAll() {
        queue.async { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    /// Nil for other pages, and for an ID that isn't YouTube's kind, so none reaches outside the folder
    func url(_ route: Route) -> URL? {
        let (kind, id): (String, String)
        switch route {
        case .album(let album): (kind, id) = ("album", album)
        case .playlist(let playlist): (kind, id) = ("playlist", playlist)
        case .artist(let artist): (kind, id) = ("artist", artist)
        default: return nil
        }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return directory.appending(path: "\(kind)-\(id).json", directoryHint: .notDirectory)
    }

    /// Deletes the pages opened longest ago until `limit` are left
    private static func trim(_ directory: URL, to limit: Int) {
        let key = URLResourceKey.contentModificationDateKey
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key]),
              files.count > limit
        else { return }
        let opened = files.map { (file: $0, at: (try? $0.resourceValues(forKeys: [key]))?.contentModificationDate ?? .distantPast) }
        for page in opened.sorted(by: { $0.at < $1.at }).prefix(files.count - limit) {
            try? FileManager.default.removeItem(at: page.file)
        }
    }
}
