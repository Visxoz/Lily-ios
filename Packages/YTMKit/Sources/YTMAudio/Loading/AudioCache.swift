import Foundation
import Synchronization

/// Downloads go to `.part` files that count only once complete; past the size cap the least recently played go first.
final class AudioCache {
    /// Where the cache lives and how large it may grow, in bytes.
    struct Location: Sendable {
        let directory: URL
        let limit: Int64
    }

    /// Complete file names held in memory so cache misses need no directory scan or engine queue hop
    final class Index: Sendable {
        private enum Names {
            case uninitialised(removed: Set<String>)
            case ready([String])
        }

        let directory: URL
        private let names = Mutex<Names>(.uninitialised(removed: []))

        init(directory: URL) {
            self.directory = directory
        }

        func populate(_ entries: Set<String>) {
            var sorted = Array(entries)
            // Printable ASCII sorts identically by character and by byte, as all video IDs do
            if sorted.allSatisfy({ $0.utf8.allSatisfy { (32...126).contains($0) } }) {
                sorted.sort()
            } else {
                sorted.sort(by: Self.precedes)
            }
            names.withLock { names in
                if case .uninitialised(let removed) = names, !removed.isEmpty {
                    names = .ready(sorted.filter { !removed.contains($0) })
                } else {
                    names = .ready(sorted)
                }
            }
        }

        // Order by whole characters like hasPrefix, so combining marks cannot split a run of matches
        private static func precedes(_ lhs: String, _ rhs: String) -> Bool {
            lhs.lexicographicallyPrecedes(rhs)
        }

        private static func lowerBound(_ key: String, in entries: [String]) -> Int {
            var low = 0, high = entries.count
            while low < high {
                let mid = low + (high - low) / 2
                if precedes(entries[mid], key) { low = mid + 1 } else { high = mid }
            }
            return low
        }

        func insert(_ name: String) {
            var name = name
            name.makeContiguousUTF8()
            names.withLock { names in
                switch names {
                case .uninitialised(var removed):
                    names = .uninitialised(removed: [])
                    removed.remove(name)
                    names = .uninitialised(removed: removed)
                case .ready(var entries):
                    let at = Self.lowerBound(name, in: entries)
                    guard at == entries.count || entries[at] != name else { return }
                    names = .ready([])
                    entries.insert(name, at: at)
                    names = .ready(entries)
                }
            }
        }

        func remove(_ name: String) {
            names.withLock { names in
                switch names {
                case .uninitialised(var removed):
                    names = .uninitialised(removed: [])
                    removed.insert(name)
                    names = .uninitialised(removed: removed)
                case .ready(var entries):
                    let at = Self.lowerBound(name, in: entries)
                    guard at < entries.count, entries[at] == name else { return }
                    names = .ready([])
                    entries.remove(at: at)
                    names = .ready(entries)
                }
            }
        }

        func remove(_ dropped: Set<String>) {
            guard !dropped.isEmpty else { return }
            names.withLock { names in
                switch names {
                case .uninitialised(var removed):
                    names = .uninitialised(removed: [])
                    removed.formUnion(dropped)
                    names = .uninitialised(removed: removed)
                case .ready(var entries):
                    names = .ready([])
                    entries.removeAll(where: dropped.contains)
                    names = .ready(entries)
                }
            }
        }

        func retain(_ kept: Set<String>) {
            names.withLock { names in
                switch names {
                case .uninitialised:
                    break
                case .ready(var entries):
                    names = .ready([])
                    entries.removeAll { !kept.contains($0) }
                    names = .ready(entries)
                }
            }
        }

        /// Nil until the cache has scanned its folder once, drops names whose files are gone on disk
        func records(prefix: String) -> [Data]? {
            let prefix = AudioCache.safeName(prefix)
            guard let matches = names.withLock({ names -> [String]? in
                guard case .ready(let entries) = names else { return nil }
                let start = Self.lowerBound(prefix, in: entries)
                return Array(entries[start...].prefix { $0.hasPrefix(prefix) })
            }) else { return nil }
            var found: [Data] = []
            var missing: Set<String> = []
            for name in matches {
                switch AudioCache.record(of: directory.appending(path: name)) {
                case .found(let data):
                    found.append(data)
                case .noRecord:
                    break
                case .missingFile:
                    missing.insert(name)
                }
            }
            if !missing.isEmpty { remove(missing) }
            return found
        }
    }

    private struct Entry {
        var size: Int64
        var mtime: timespec
    }

    let directory: URL
    private let directoryPath: String
    let index: Index
    private var limit: Int64
    private let files = FileManager.default
    /// Loaders on each file name, as the same song can play twice at once.
    private var reading: [String: Int] = [:]
    /// In-memory LRU index seeded at launch so commits skip full directory scans until over cap
    private var entries: [String: Entry] = [:]
    private var totalBytes: Int64 = 0
    /// The lossless copies' share of `totalBytes`
    private var losslessBytes: Int64 = 0
    private var dirMtime = timespec()
    private var needsRescan = false
    private static let partSuffix = ".part"
    /// A lossless copy's key ends in Monochrome's itag, which this module can't see; StreamRecoveryTests keeps them in step
    static let losslessSuffix = "-90000"
    private static let mtimeTouchInterval = 60

    /// Works on the disk, so it is made on the engine's queue. Trims to the cap, if it has one.
    init(_ location: Location, index: Index? = nil) {
        directory = location.directory
        directoryPath = location.directory.path(percentEncoded: false)
        limit = location.limit
        self.index = index ?? Index(directory: location.directory)
        try? files.createDirectory(at: directory, withIntermediateDirectories: true)
        var stale: [String] = []
        Self.visitFiles(in: directory) { name, fd in
            if name.hasSuffix(Self.partSuffix) {
                stale.append(name)
            } else {
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
                entries[name] = Entry(size: info.st_size, mtime: info.st_mtimespec)
                count(name, info.st_size)
            }
        }
        for name in stale { _ = removeFile(at: directory.appending(path: name)) }
        recordDirectoryAfterMutation()
        if limit < .max {
            evict()
        }
        self.index.populate(Set(entries.keys))
    }

    static var defaultDirectory: URL {
        URL.cachesDirectory.appending(path: "audio", directoryHint: .isDirectory)
    }

    private static func wholeInfo(path: String, length: Int64) -> stat? {
        var info = stat()
        guard path.withCString({ lstat($0, &info) == 0 }), info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info.st_size > 0 && (length <= 0 || info.st_size == length) ? info : nil
    }

    /// Whether `url` holds a whole copy: there, and of the expected length, as a file of another length is another
    /// encode.
    static func isWhole(_ url: URL, length: Int64) -> Bool {
        url.isFileURL && wholeInfo(path: url.path(percentEncoded: false), length: length) != nil
    }

    /// Whether a complete copy is on disk without updating its modification time
    func hasComplete(cacheKey: String, contentLength: Int64? = nil) -> Bool {
        Self.isWhole(file(for: cacheKey), length: contentLength ?? 0)
    }

    /// The complete file for `key`, marked as just played.
    func completeFile(for key: String, length: Int64) -> URL? {
        let name = Self.safeName(key)
        let url = directory.appending(path: name)
        let path = url.path(percentEncoded: false)
        guard let info = Self.wholeInfo(path: path, length: length) else { return nil }
        var now = timespec()
        clock_gettime(CLOCK_REALTIME, &now)
        let age = now.tv_sec - info.st_mtimespec.tv_sec
        if age >= Self.mtimeTouchInterval || age < 0 {
            if path.withCString({ utimensat(AT_FDCWD, $0, nil, AT_SYMLINK_NOFOLLOW) == 0 }) {
                entries[name]?.mtime = now
            }
        } else {
            // Skip disk touch inside the throttle window while keeping in-memory LRU order exact
            entries[name]?.mtime = now
        }
        return url
    }

    /// Each download has its own part, so the same song playing twice at once never shares one.
    func makePart(for key: String) throws -> URL {
        noteDirectoryBeforeMutation()
        let url = partURL(for: key)
        guard files.createFile(atPath: url.path(percentEncoded: false), contents: nil) else {
            throw AudioFailure.storage
        }
        recordDirectoryAfterMutation()
        return url
    }

    @discardableResult
    func commit(_ part: URL, as key: String, record: Data? = nil) -> Bool {
        noteDirectoryBeforeMutation()
        let name = Self.safeName(key)
        let urlPath = directory.appending(path: name).path(percentEncoded: false)
        if let record { Self.keep(record, on: part) }
        // rename(2) replaces any older file atomically, and readers of the part keep reading, as their descriptors
        // follow the file.
        guard rename(part.path(percentEncoded: false), urlPath) == 0 else {
            discard(part)
            return false
        }
        recordDirectoryAfterMutation()
        var info = stat()
        // A lossless copy over its whole share plays on from its open descriptor but isn't kept
        if Self.isLossless(name), limit < .max, urlPath.withCString({ lstat($0, &info) == 0 }), info.st_size > limit / 2 {
            if removeFile(at: directory.appending(path: name)) {
                dropEntry(name)
                index.remove(name)
            } else {
                needsRescan = true
            }
            recordDirectoryAfterMutation()
            return false
        }
        if urlPath.withCString({ lstat($0, &info) == 0 }) {
            if let previous = entries.updateValue(Entry(size: info.st_size, mtime: info.st_mtimespec), forKey: name) {
                count(name, -previous.size)
            }
            count(name, info.st_size)
        } else {
            needsRescan = true
        }
        index.insert(name)
        evict(sparing: name)
        return true
    }

    func discard(_ part: URL) {
        noteDirectoryBeforeMutation()
        _ = removeFile(at: part)
        recordDirectoryAfterMutation()
    }

    /// APFS clones the copy, so it takes no time.
    func adopt(_ file: URL, as key: String) -> Bool {
        noteDirectoryBeforeMutation()
        let part = partURL(for: key)
        do {
            try files.copyItem(at: file, to: part)
        } catch {
            // A copy cut short by a full disk
            discard(part)
            return false
        }
        recordDirectoryAfterMutation()
        return commit(part, as: key)
    }

    /// The bytes of complete files.
    func size() -> Int64 {
        if needsRescan || directoryChanged() { rescan() }
        return totalBytes
    }

    /// Downloads under way carry on, and files still being read stay readable until closed.
    func clear() {
        removeAll(except: [])
    }

    func remove(_ key: String) {
        noteDirectoryBeforeMutation()
        let name = Self.safeName(key)
        if removeFile(at: directory.appending(path: name)) {
            dropEntry(name)
            recordDirectoryAfterMutation()
            index.remove(name)
        }
    }

    /// Parts under way are left to finish.
    func removeAll(except keys: Set<String>) {
        noteDirectoryBeforeMutation()
        let kept = Set(keys.map(Self.safeName))
        var failed: Set<String> = []
        var dropped: [String] = []
        Self.visitFiles(in: directory) { name, _ in
            if !name.hasSuffix(Self.partSuffix), !kept.contains(name) { dropped.append(name) }
        }
        for name in dropped {
            if removeFile(at: directory.appending(path: name)) {
                dropEntry(name)
            } else {
                failed.insert(name)
            }
        }
        if kept.isEmpty && failed.isEmpty {
            entries.removeAll()
            totalBytes = 0
            losslessBytes = 0
            needsRescan = false
            recordDirectoryAfterMutation()
        } else if needsRescan {
            rescan()
        } else {
            recordDirectoryAfterMutation()
        }
        index.retain(failed.isEmpty ? kept : kept.union(failed))
    }

    /// Lossless copies are of no use with Lossless off, while files being read stay readable until closed
    func removeLossless() {
        noteDirectoryBeforeMutation()
        var dropped: [String] = []
        Self.visitFiles(in: directory) { name, _ in
            if Self.isLossless(name) { dropped.append(name) }
        }
        let removed = Set(dropped.filter { removeFile(at: directory.appending(path: $0)) })
        removed.forEach(dropEntry)
        recordDirectoryAfterMutation()
        index.remove(removed)
    }

    private static func isLossless(_ name: String) -> Bool {
        name.hasSuffix(losslessSuffix)
    }

    func setLimit(_ bytes: Int64) {
        let lower = bytes < limit
        limit = bytes
        if lower { evict() }
    }

    /// A file being read stays past the cap, so a mix over it is not fetched again on a replay.
    func hold(_ key: String) {
        reading[Self.safeName(key), default: 0] += 1
    }

    func release(_ key: String) {
        let name = Self.safeName(key)
        if let count = reading[name] { reading[name] = count > 1 ? count - 1 : nil }
    }

    /// Evicts least-recently-used entries from memory, rescanning disk only if external changes drifted the index.
    /// Lossless copies first keep to half the cap between them, so they never push out every YouTube copy
    @discardableResult
    private func evict(sparing kept: String? = nil) -> Set<String> {
        guard limit < .max else { return [] }
        if needsRescan {
            rescan()
        }
        return trim(to: limit / 2, sparing: kept, losslessOnly: true).union(trim(to: limit, sparing: kept, losslessOnly: false))
    }

    private func trim(to budget: Int64, sparing kept: String?, losslessOnly: Bool) -> Set<String> {
        func used() -> Int64 { losslessOnly ? losslessBytes : totalBytes }
        var bytes = used()
        guard bytes > budget else { return [] }
        if directoryChanged() {
            rescan()
            bytes = used()
            guard bytes > budget else { return [] }
        }
        var candidates: [(name: String, used: timespec)] = []
        candidates.reserveCapacity(entries.count)
        for (name, entry) in entries where name != kept && reading[name] == nil && (!losslessOnly || Self.isLossless(name)) {
            candidates.append((name, entry.mtime))
        }
        candidates.sort { ($0.used.tv_sec, $0.used.tv_nsec) < ($1.used.tv_sec, $1.used.tv_nsec) }
        var removed: Set<String> = []
        var hitMissing = false
        for candidate in candidates {
            guard bytes > budget else { break }
            let name = candidate.name
            let path = directory.appending(path: name).path(percentEncoded: false)
            let status = path.withCString { unlink($0) == 0 ? 0 : errno }
            if status == 0 || status == ENOENT {
                removed.insert(name)
                bytes -= entries[name]?.size ?? 0
                dropEntry(name)
                if status == ENOENT {
                    hitMissing = true
                    break
                }
            }
        }
        if !removed.isEmpty {
            index.remove(removed)
            recordDirectoryAfterMutation()
        }
        if hitMissing {
            rescan()
            removed.formUnion(trim(to: budget, sparing: kept, losslessOnly: losslessOnly))
        }
        return removed
    }

    private func rescan() {
        var scanned: [String: Entry] = [:]
        (totalBytes, losslessBytes) = (0, 0)
        visitCompleteFiles { name, info in
            scanned[name] = Entry(size: info.st_size, mtime: info.st_mtimespec)
            count(name, info.st_size)
        }
        entries = scanned
        needsRescan = false
        recordDirectoryAfterMutation()
        index.populate(Set(scanned.keys))
    }

    private func dropEntry(_ name: String) {
        if let previous = entries.removeValue(forKey: name) {
            count(name, -previous.size)
        }
    }

    private func count(_ name: String, _ bytes: Int64) {
        totalBytes += bytes
        if Self.isLossless(name) { losslessBytes += bytes }
    }

    private func currentDirMtime() -> timespec {
        var info = stat()
        guard directoryPath.withCString({ stat($0, &info) == 0 }) else { return timespec() }
        return info.st_mtimespec
    }

    private func directoryChanged() -> Bool {
        let current = currentDirMtime()
        return current.tv_sec != dirMtime.tv_sec || current.tv_nsec != dirMtime.tv_nsec
    }

    private func noteDirectoryBeforeMutation() {
        if !needsRescan, directoryChanged() {
            needsRescan = true
        }
    }

    private func recordDirectoryAfterMutation() {
        dirMtime = currentDirMtime()
    }

    /// True if the file was deleted or already missing so the index stays honest
    private func removeFile(at url: URL) -> Bool {
        url.path(percentEncoded: false).withCString { unlink($0) == 0 || errno == ENOENT }
    }

    private func file(for key: String) -> URL {
        directory.appending(path: Self.safeName(key))
    }

    private func partURL(for key: String) -> URL {
        directory.appending(path: "\(Self.safeName(key)).\(UUID().uuidString)\(Self.partSuffix)")
    }

    /// Static, as an instance trims parts on the engine's queue
    static func cachedFiles(in directory: URL, prefix: String) -> [URL] {
        let prefix = safeName(prefix)
        var matches: [URL] = []
        visitFiles(in: directory) { name, _ in
            if name.hasPrefix(prefix), !name.hasSuffix(partSuffix) {
                matches.append(directory.appending(path: name))
            }
        }
        return matches
    }

    /// Read names directly, creating a Foundation URL for each song dominates large cache scans
    private static func visitFiles(in directory: URL, _ visit: (String, Int32) -> Void) {
        guard let nameOffset = MemoryLayout<dirent>.offset(of: \.d_name),
              let dir = opendir(directory.path(percentEncoded: false)) else { return }
        defer { closedir(dir) }
        let fd = dirfd(dir)
        while let entry = readdir(dir) {
            let type = entry.pointee.d_type
            guard type == DT_REG || type == DT_UNKNOWN else { continue }
            let length = Int(entry.pointee.d_namlen)
            // Darwin packs variable-length records, including only the bytes needed for this name
            guard length > 0, nameOffset + length < Int(entry.pointee.d_reclen) else { continue }
            let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(entry) + nameOffset, count: length)
            guard let name = String(validating: bytes, as: UTF8.self), name != ".", name != ".." else { continue }
            if type == DT_UNKNOWN {
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            }
            visit(name, fd)
        }
    }

    private func visitCompleteFiles(_ visit: (String, stat) -> Void) {
        Self.visitFiles(in: directory) { name, fd in
            var info = stat()
            guard !name.hasSuffix(Self.partSuffix), fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { return }
            visit(name, info)
        }
    }

    /// Keys are video IDs and itags, but nothing from outside names a path unchecked.
    static func safeName(_ key: String) -> String {
        // Video IDs and format numbers already fit, so an offline queue search needn't rebuild each key
        if key.utf8.allSatisfy({ byte in
            switch byte {
            case 48...57, 65...90, 97...122, UInt8(ascii: "-"), UInt8(ascii: "_"): true
            default: false
            }
        }) { return key }
        return String(key.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_" })
    }
}
