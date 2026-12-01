import Foundation
import os

/// Whole pages kept in Caches to open at once and offline, the oldest going past `limit`, one serial queue ordering reads after writes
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
        let data = await withCheckedContinuation { (read: CheckedContinuation<Data?, Never>) in
            queue.async {
                let data = try? Data(contentsOf: url)
                if data != nil {
                    try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: url.path(percentEncoded: false))
                }
                read.resume(returning: data)
            }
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

    /// Whole pages only, a long playlist's first batch would stand in as a shorter one
    public func save(_ page: Page, for route: Route) {
        guard page.more == nil, let url = url(route) else { return }
        queue.async { [directory, limit] in
            // Only a new file can take the folder past the limit
            let added = !FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            let data: Data
            do {
                data = try JSONEncoder().encode(page.kept)
            } catch {
                Self.log.error("A page could not be saved: \(error.localizedDescription, privacy: .public)")
                return
            }
            guard url.save(data, log: Self.log) else { return }
            if added { Self.trim(directory, to: limit) }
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

    func removeAll() {
        queue.async { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    /// Nil for other pages or a non-YouTube ID, so none reaches outside the folder
    func url(_ route: Route) -> URL? {
        guard let (kind, id) = route.cardID, !id.isEmpty, id.isYouTubeIDText else { return nil }
        return directory.appending(path: "\(kind.rawValue)-\(id).json", directoryHint: .notDirectory)
    }

    /// Opened longest ago go first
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
