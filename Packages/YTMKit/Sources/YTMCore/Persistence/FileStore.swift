import Foundation
import os
import Synchronization

public enum StoreFile: String, Sendable {
    case settings, session, history, searches, home, visitor
    /// Plays Last.fm and ListenBrainz have yet to take.
    case scrobbles, listens
    /// The Premium path's trimmed player script.
    case player
    /// Player versions this build can't read, so broken base.js files aren't refetched
    case playerUnreadable = "player-unreadable"
    case downloads
    /// Library as it last loaded, for the account signed in.
    case library
    /// The account's library artists, a cache aged by the file's date
    case libraryArtists = "library-artists"
    /// Lyrics sources and timing set by hand, per song
    case lyrics
    /// In a settings backup only when ticked
    case replay
    /// For the account signed in
    case radar
    /// Where episodes were left and each show's speed
    case episodes
    /// The user's own files, per phone
    case files
    /// SponsorBlock's parts of videos played or downloaded
    case segments
    /// Versions picked by hand to play in songs' places
    case versions
    /// Automix's analyses per file played
    case automix
    /// Playlists and saved albums kept on the phone for when signed out
    case locals
    /// WEB_REMIX's client version the daily check last found
    case clientVersion = "client-version"

    /// The files list, out as its copies are so a restore never brings it back without them, and caches made again
    var leftOutOfBackups: Bool {
        self == .files || self == .automix || self == .playerUnreadable || self == .libraryArtists || self == .clientVersion
    }
}

/// JSON files in Application Support/Lily/. Writes run in order on one serial queue, atomically, and one overtaken
/// by a newer save is skipped.
public final class FileStore: Sendable {
    public static let shared = FileStore(
        directory: URL.applicationSupportDirectory.appending(path: "Lily", directoryHint: .isDirectory)
    )

    private let directory: URL
    private let queue = DispatchQueue(label: "Lily.FileStore", qos: .utility)
    /// The newest save ticket per file, so older ones queued behind it are skipped.
    private let latest = Mutex<[StoreFile: UInt64]>([:])
    /// Unreadable player versions cached per store, populated and mutated under `queue`
    private let unreadablePlayers = Mutex<[String]?>(nil)
    /// The app version stamped on the unreadable player list, as a later one's trimmer may read those players
    private let build: String?
    /// Queue-isolated codec instances, only touched on `queue`
    private let encoder = JSONEncoder()
    private let queueDecoder = JSONDecoder()
    private static let log = Logger(subsystem: "Lily", category: "FileStore")

    /// `directory` is created on the first save.
    init(directory: URL, build: String? = AppRelease.version) {
        self.directory = directory
        self.build = build
    }

    /// The unreadable player versions and the build that found them
    private struct UnreadablePlayers: Codable, Sendable {
        let build: String?
        let ids: [String]
    }

    /// Downloaded songs and their artwork, apart from the JSON files.
    public var downloads: URL {
        directory.appending(path: "Downloads", directoryHint: .isDirectory)
    }

    /// The user's own songs, apart from downloads, whose folders are swept of what they don't list
    public var files: URL {
        directory.appending(path: "Files", directoryHint: .isDirectory)
    }

    /// Kept as fetched, CSV rather than JSON
    var aiArtists: URL {
        directory.appending(path: "ai-artists.csv", directoryHint: .notDirectory)
    }

    private func url(_ file: StoreFile) -> URL {
        directory.appending(path: file.rawValue + ".json", directoryHint: .notDirectory)
    }

    /// Waits for saves already queued, so it reads the latest; call it off the main actor.
    public func load<T: Decodable>(_ type: T.Type, from file: StoreFile) -> T? {
        let url = url(file)
        guard let data = queue.sync(execute: { try? Data(contentsOf: url) }) else { return nil }
        return decode(type, from: data, file: file)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data, file: StoreFile) -> T? {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Self.log.error("\(file.rawValue, privacy: .public).json could not be read: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    /// Off the caller's thread, the last asked for winning, `droppingSetAside` dropping a copy set aside, `modifiedAt` dating it
    public func save<T: Encodable & Sendable>(_ value: T, to file: StoreFile, droppingSetAside: Bool = false, modifiedAt: Date? = nil) {
        let ticket = nextTicket(for: file)
        let url = url(file)
        queue.async {
            guard self.isLatest(ticket, for: file) else { return }
            do {
                guard try url.save(self.encoder.encode(value), log: Self.log) else { return }
                // An atomic write is a new file without the flag
                if file.leftOutOfBackups { url.excludeFromBackups() }
                if let modifiedAt { url.touch(at: modifiedAt) }
                if droppingSetAside { try? FileManager.default.removeItem(at: Self.aside(url)) }
            } catch {
                Self.log.error("\(file.rawValue, privacy: .public).json could not be saved: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    /// Leaves `group` once every save queued so far is written
    public func finishSaves(in group: DispatchGroup) {
        group.enter()
        queue.async { group.leave() }
    }

    /// Overtakes queued saves, any copy set aside going too
    public func remove(_ file: StoreFile) {
        _ = nextTicket(for: file)
        let url = url(file)
        queue.async {
            if file == .playerUnreadable { self.unreadablePlayers.withLock { $0 = nil } }
            for url in [url, Self.aside(url)] { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Reads the cached unreadable player list, loading lazily from disk on `queue`
    func isUnreadablePlayer(_ id: String) -> Bool {
        if let cached = unreadablePlayers.withLock({ $0 }) {
            return cached.contains(id)
        }
        return queue.sync { unreadablePlayerIds().contains(id) }
    }

    /// Serialises unreadable player updates with disk persistence so concurrent marks never race
    func markUnreadablePlayer(_ id: String, cap: Int) {
        queue.sync {
            var ids = unreadablePlayerIds()
            ids.removeAll { $0 == id }
            ids.append(id)
            if ids.count > cap { ids.removeFirst(ids.count - cap) }
            unreadablePlayers.withLock { $0 = ids }
            save(UnreadablePlayers(build: build, ids: ids), to: .playerUnreadable)
        }
    }

    /// Cached, else this build's list from disk, on `queue`, another build's or an unstamped older one is dropped
    private func unreadablePlayerIds() -> [String] {
        if let cached = unreadablePlayers.withLock({ $0 }) { return cached }
        let saved = (try? Data(contentsOf: url(.playerUnreadable))).flatMap { try? queueDecoder.decode(UnreadablePlayers.self, from: $0) }
        let ids = saved.flatMap { $0.build == build ? $0.ids : nil } ?? []
        unreadablePlayers.withLock { $0 = ids }
        return ids
    }

    /// For one saved before it was flagged
    package func excludeFromBackups(_ file: StoreFile) {
        let url = url(file)
        queue.async { url.excludeFromBackups() }
    }

    private enum ReadResult {
        case data(Data)
        case missing
        case locked
    }

    /// Reads once on `queue`, checking existence only on failure to tell a locked file from a missing one
    private func read(_ file: StoreFile) -> ReadResult {
        let url = url(file)
        return queue.sync {
            do {
                return .data(try Data(contentsOf: url))
            } catch {
                return FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) ? .locked : .missing
            }
        }
    }

    /// There but unreadable as before first unlock, waits for queued saves so call it off the main actor
    package func isUnreadable(_ file: StoreFile) -> Bool {
        let url = url(file)
        return queue.sync {
            FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
                && (try? Data(contentsOf: url, options: .mappedIfSafe)) == nil
        }
    }

    /// Nil while locked so nothing saves over it, else the file or empty, call it off the main actor
    package func loadUnlessLocked<T: Decodable>(_ type: T.Type, from file: StoreFile, or empty: @autoclosure () -> T) -> T? {
        switch read(file) {
        case .data(let data): return decode(type, from: data, file: file) ?? empty()
        case .missing: return empty()
        case .locked: return nil
        }
    }

    /// As loadUnlessLocked, but one that won't decode is set aside first so the next save keeps it
    package func loadSettingAside<T: Decodable>(_ type: T.Type, from file: StoreFile, or empty: @autoclosure () -> T) -> T? {
        switch read(file) {
        case .data(let data):
            if let value = decode(type, from: data, file: file) { return value }
            setAside(file)
            return empty()
        case .missing:
            return empty()
        case .locked:
            return nil
        }
    }

    /// Waits for saves already queued, so call it off the main actor
    package func exists(_ file: StoreFile) -> Bool {
        isThere(url(file))
    }

    /// Modification time after queued saves, nil when absent, call off the main actor
    public func modifiedAt(_ file: StoreFile) -> Date? {
        let url = url(file)
        return queue.sync {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
    }

    /// Returns the remaining count, nil if a later insert should retry
    @discardableResult
    package static func trimDirectory(_ folder: URL, keeping limit: Int) -> Int? {
        let keep = max(0, limit)
        // APFS can count entries without listing them, discard any count cached before the write
        var current = folder
        current.removeCachedResourceValue(forKey: .directoryEntryCountKey)
        if let count = try? current.resourceValues(forKeys: [.directoryEntryCountKey]).directoryEntryCount, count <= keep {
            return count
        }
        let path = folder.path(percentEncoded: false)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
        guard names.count > keep else { return names.count }
        // Read dates relative to one open directory, without building a URL per song
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        typealias Entry = (name: String, time: timespec)
        var dated: [Entry] = []
        var complete = true
        dated.reserveCapacity(names.count)
        for name in names {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { complete = false }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            dated.append((name, info.st_mtimespec))
        }
        let excess = dated.count - keep
        guard excess > 0 else { return complete ? dated.count : nil }
        func older(_ a: Entry, _ b: Entry) -> Bool {
            (a.time.tv_sec, a.time.tv_nsec) < (b.time.tv_sec, b.time.tv_nsec)
        }
        // A single new file normally displaces just one other file
        if excess == 1, let oldest = dated.indices.min(by: { older(dated[$0], dated[$1]) }) {
            dated.swapAt(0, oldest)
        } else {
            dated.sort(by: older)
        }
        // Still try the other victims if one fails, then count afresh on the next insert
        for entry in dated.prefix(excess) {
            if unlinkat(fd, entry.name, 0) != 0, errno != ENOENT { complete = false }
        }
        return complete ? keep : nil
    }

    /// For an undecodable file, one locked before first unlock stays
    public func setAside(_ file: StoreFile) {
        let url = url(file)
        queue.async {
            guard (try? Data(contentsOf: url, options: .mappedIfSafe)) != nil else { return }
            try? FileManager.default.moveItem(at: url, to: Self.aside(url))
        }
    }

    /// Waits for queued saves so call it off the main actor
    package func isSetAside(_ file: StoreFile) -> Bool {
        isThere(Self.aside(url(file)))
    }

    /// After queued saves
    private func isThere(_ url: URL) -> Bool {
        queue.sync { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }
    }

    private static func aside(_ url: URL) -> URL {
        url.appendingPathExtension("unreadable")
    }

    private func nextTicket(for file: StoreFile) -> UInt64 {
        latest.withLock { tickets in
            let ticket = tickets[file, default: 0] + 1
            tickets[file] = ticket
            return ticket
        }
    }

    private func isLatest(_ ticket: UInt64, for file: StoreFile) -> Bool {
        latest.withLock { $0[file] == ticket }
    }
}

extension Duration {
    /// Zero without `start`, or for one ahead of `now` from a clock since put right
    static func left(of interval: Duration, since start: Date?, now: Date) -> Duration {
        guard let start, start <= now else { return .zero }
        return max(interval - .seconds(now.timeIntervalSince(start)), .zero)
    }
}

/// Files written whole
extension URL {
    /// Zero without a file
    func timeLeft(under age: Duration) -> Duration {
        let modified = try? resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return .left(of: age, since: modified, now: .now)
    }

    package func excludeFromBackups() {
        var url = self
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Bytes on disk of the folder's own files `counts` takes, zero without the folder
    package func folderBytes(counting counts: (URL) -> Bool = { _ in true }) -> Int64 {
        let key = URLResourceKey.totalFileAllocatedSizeKey
        let files = (try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: [key])) ?? []
        return files.reduce(0) { total, file in
            guard counts(file) else { return total }
            return total + Int64((try? file.resourceValues(forKeys: [key]))?.totalFileAllocatedSize ?? 0)
        }
    }

    /// Deletes the folder's own files `matches` takes, leaving any that won't go
    package func removeFiles(where matches: (URL) -> Bool = { _ in true }) {
        let files = (try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil)) ?? []
        for file in files where matches(file) { try? FileManager.default.removeItem(at: file) }
    }

    /// Marks the file as just used, for a trim's order, false when there is none
    @discardableResult
    package func touch(at date: Date = .now) -> Bool {
        (try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path(percentEncoded: false))) != nil
    }

    /// Failures only logged, as a copy is fetched or saved again
    @discardableResult
    package func save(_ data: Data, log: Logger) -> Bool {
        do {
            try data.write(to: self, options: .atomic)
            return true
        } catch {
            do {
                try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: self, options: .atomic)
                return true
            } catch {
                log.error("\(self.lastPathComponent, privacy: .public) could not be saved: \(error.localizedDescription, privacy: .private)")
                return false
            }
        }
    }
}
