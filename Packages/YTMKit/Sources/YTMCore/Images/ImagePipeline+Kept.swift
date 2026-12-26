import CoreGraphics
import Foundation
import os

extension ImagePipeline {
    /// Keeps `url`'s artwork in the `downloads` folder until `keepOnly` lets it go, so it shows offline
    @concurrent
    package func keep(_ url: String, in downloads: URL) async {
        let folder = Self.artwork(in: downloads)
        let file = Self.hashedFile(Thumbnail.canonicalKey(url), in: folder)
        let key = file.path(percentEncoded: false)
        _ = try? await keeping.value(for: key) { [self, cache, transfers] in
            guard !self.hasKept(url, in: downloads) else { return }
            if let requestURL = Self.requestURL(url, edge: Self.playerEdge) {
                let baseRequest = Self.request(for: requestURL)
                let lookup = Self.cacheLookup(for: baseRequest, in: cache)
                let data: Data
                if case .fresh(let cached) = lookup, Self.source(cached) != nil {
                    data = cached
                } else {
                    var request = baseRequest
                    if case .fresh = lookup {
                        cache.removeCachedResponse(for: baseRequest)
                        request.cachePolicy = .reloadIgnoringLocalCacheData
                    }
                    do {
                        data = try await transfers.data(for: request, stale: lookup.stale, use: .save).data
                        // A broken picture would otherwise count as saved forever
                        guard Self.source(data) != nil else {
                            cache.removeCachedResponse(for: baseRequest)
                            return
                        }
                    } catch {
                        // A lost connection or a refusal that may pass leaves it for another time
                        guard let status = (error as? YTMError)?.status, [404, 410].contains(status) else { return }
                        data = Data()
                    }
                }
                // Release the duplicate only once the offline copy is safely on disk
                if file.save(data, log: Self.log) {
                    self.updateKeptIndex(in: folder, adding: [file.lastPathComponent])
                    if !data.isEmpty { cache.removeCachedResponse(for: baseRequest) }
                }
            } else if file.save(Data(), log: Self.log) {
                self.updateKeptIndex(in: folder, adding: [file.lastPathComponent])
            }
        }
    }

    package func hasKept(_ url: String, in downloads: URL) -> Bool {
        keptName(for: ResolvedURL(url), in: Self.artwork(in: downloads)) != nil
    }

    /// Decodes embedded audio tag artwork with the pixel-bomb guard and saves it in `downloads`'s artwork folder
    @discardableResult
    package func keepEmbedded(_ data: Data, for url: String, in downloads: URL) -> CGImage? {
        let folder = Self.artwork(in: downloads)
        guard let image = Self.decode(data, edge: Self.playerEdge),
              let jpeg = Self.jpeg(image)
        else { return nil }
        let file = Self.hashedFile(Thumbnail.canonicalKey(url), in: folder)
        guard file.save(jpeg, log: Self.log) else { return nil }
        updateKeptIndex(in: folder, adding: [file.lastPathComponent])
        return image
    }

    @concurrent
    package func keepOnly(_ urls: Set<String>, in downloads: URL) async {
        let folder = Self.artwork(in: downloads)
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(atPath: folder.path(percentEncoded: false)) else {
            return
        }
        if entries.isEmpty {
            // A keep may land right after the empty listing, so the next lookup scans afresh
            let key = folderKey(for: folder)
            keptIndex.withLock { index in
                index.generation &+= 1
                index.folders[key] = nil
            }
            return
        }
        var onDisk = Set(entries)
        var kept = Set<String>()
        var added: [String] = []
        var removed: [String] = []
        for url in urls {
            let canonicalKey = Thumbnail.canonicalKey(url)
            let canonicalName = Self.hashedName(canonicalKey)
            if canonicalKey != url, !onDisk.contains(canonicalName) {
                let legacyName = Self.hashedName(url)
                if onDisk.contains(legacyName) {
                    let legacy = folder.appending(path: legacyName)
                    let canonical = folder.appending(path: canonicalName)
                    if (try? files.moveItem(at: legacy, to: canonical)) != nil {
                        onDisk.remove(legacyName)
                        onDisk.insert(canonicalName)
                        removed.append(legacyName)
                        added.append(canonicalName)
                    } else {
                        kept.insert(legacyName)
                    }
                }
            }
            kept.insert(canonicalName)
        }
        for name in onDisk where !kept.contains(name) {
            if (try? files.removeItem(at: folder.appending(path: name))) != nil {
                removed.append(name)
            }
        }
        if !added.isEmpty || !removed.isEmpty {
            updateKeptIndex(in: folder, adding: added, removing: removed)
        }
    }

    static func artwork(in downloads: URL) -> URL {
        downloads.appending(path: "Artwork", directoryHint: .isDirectory)
    }

    static func folderKey(_ folder: URL) -> String {
        let path = folder.standardizedFileURL.path(percentEncoded: false)
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func folderKey(for folder: URL) -> String {
        folder == keptFolder ? keptFolderKey : Self.folderKey(folder)
    }

    func keptNames(
        in folder: URL,
        scan: (String) -> Set<String> = { Set((try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? []) }
    ) -> Set<String> {
        let key = folderKey(for: folder)
        while true {
            let snapshot: (names: Set<String>?, generation: UInt64) = keptIndex.withLock { index in
                (index.folders[key], index.generation)
            }
            if let names = snapshot.names { return names }
            let loaded = scan(key)
            let settled: Set<String>? = keptIndex.withLock { index in
                if let existing = index.folders[key] { return existing }
                guard index.generation == snapshot.generation else { return nil }
                index.folders[key] = loaded
                return loaded
            }
            if let settled { return settled }
        }
    }

    private func updateKeptIndex(in folder: URL, adding: [String] = [], removing: [String] = []) {
        let key = folderKey(for: folder)
        keptIndex.withLock { index in
            index.generation &+= 1
            // Only touch an existing index so an unscanned folder still finds earlier launches' files
            guard index.folders[key] != nil else { return }
            // Mutating in place, copying the set out first would duplicate every name on each save
            for name in removing { index.folders[key]?.remove(name) }
            for name in adding { index.folders[key]?.insert(name) }
        }
    }

    /// Canonical filename first, falling back to the legacy raw-URL hash so existing offline downloads stay readable
    func keptName(for resolved: ResolvedURL, in folder: URL) -> String? {
        let names = keptNames(in: folder)
        guard !names.isEmpty else { return nil }
        let canonical = Self.hashedName(resolved.canonicalKey)
        if names.contains(canonical) { return canonical }
        if resolved.canonicalKey != resolved.raw {
            let legacy = Self.hashedName(resolved.raw)
            if names.contains(legacy) { return legacy }
        }
        return nil
    }

    /// Reads offline artwork when indexed, ignoring empty tombstones
    func readKept(_ resolved: ResolvedURL, in folder: URL) -> Data? {
        guard let name = keptName(for: resolved, in: folder) else { return nil }
        guard let data = try? Data(contentsOf: folder.appending(path: name)) else {
            updateKeptIndex(in: folder, removing: [name])
            return nil
        }
        return data.isEmpty ? nil : data
    }
}
