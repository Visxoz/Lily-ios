import Foundation
import os
import Synchronization

/// AutoEq's headphone corrections, each model's top-ranked measurement
public enum AutoEq {
    public struct Model: Hashable, Sendable {
        public let name: String
        /// Under `results`, percent-encoded
        let path: String
    }

    private static let results = "/jaakkopasanen/AutoEq/master/results/"
    /// AutoEq adds models rarely
    private static let freshFor: Duration = .seconds(7 * 24 * 60 * 60)
    /// About eight times the list today
    private static let listLimit = 4 << 20
    /// A correction is under 500 bytes
    private static let profileLimit = 16 << 10
    /// Fewer means a cut-off answer
    static let minModels = 1_000
    /// Few enough to lay out at once
    private static let shown = 50
    private static var file: URL { URL.cachesDirectory.appending(path: "autoeq.md", directoryHint: .notDirectory) }
    private struct CachedList: Sendable {
        let file: URL
        let sec: Int
        let nsec: Int
        let size: Int64
        let models: [Model]
    }

    private static let listCalls = Joined<URL, [Model]>()
    private static let listCache = Mutex<CachedList?>(nil)
    private static let gainCalls = Joined<String, [Float]>()
    private static let gainCache = Mutex(LRUCache<String, [Float]>(limit: 64))
    private static let unreadList = YTMError(.parse, String(localized: "AutoEq's list of headphones couldn't be read."))
    private static let unreadProfile = YTMError(.parse, String(localized: "AutoEq's correction for these headphones couldn't be read."))
    private static let log = Logger(subsystem: "Lily", category: "AutoEq")

    /// A copy under a week old, else a fresh one, else any copy
    @concurrent
    public static func models() async throws -> [Model] {
        try await models(file: file, session: HTTP.api)
    }

    @concurrent
    static func models(file: URL, session: URLSession) async throws -> [Model] {
        try await listCalls.value(for: file) {
            let stamp = fileStamp(file)
            let existing: [Model]?
            if let stamp, let cached = listCache.withLock({ $0 }),
               cached.file == file, cached.sec == stamp.sec, cached.nsec == stamp.nsec, cached.size == stamp.size {
                existing = cached.models
            } else {
                existing = kept(in: file)
                if let existing, let stamp {
                    listCache.withLock { $0 = CachedList(file: file, sec: stamp.sec, nsec: stamp.nsec, size: stamp.size, models: existing) }
                }
            }
            if let existing, file.timeLeft(under: freshFor) > .zero { return existing }
            do {
                let url = try validatedURL(for: results + "README.md")
                let loaded = try await HTTP.conditionalFile(
                    at: file, from: url, existing: existing, session: session,
                    allowing: HTTP.githubFiles, limit: listLimit, log: log, unread: unreadList
                ) { list in
                    let fetched = models(in: list)
                    return fetched.count >= minModels ? fetched : nil
                }
                if let updated = fileStamp(file) {
                    listCache.withLock { $0 = CachedList(file: file, sec: updated.sec, nsec: updated.nsec, size: updated.size, models: loaded) }
                }
                return loaded
            } catch {
                if let existing { return existing }
                throw error
            }
        }
    }

    /// Reads mtime and size directly via `stat` so Foundation's `URL` resource cache never holds stale dates
    private static func fileStamp(_ file: URL) -> (sec: Int, nsec: Int, size: Int64)? {
        var info = stat()
        guard stat(file.path(percentEncoded: false), &info) == 0 else { return nil }
        return (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_size)
    }

    /// Ten gains in dB, one per band
    @concurrent
    public static func gains(of model: Model) async throws -> [Float] {
        try await gains(of: model, session: HTTP.api)
    }

    @concurrent
    static func gains(of model: Model, session: URLSession) async throws -> [Float] {
        let folder = model.path.split(separator: "/").last ?? ""
        let url = try validatedURL(for: "\(results)\(model.path)/\(folder)%20FixedBandEQ.txt")
        if let cached = gainCache.withLock({ $0.value(for: model.path) }) { return cached }
        return try await gainCalls.value(for: model.path) {
            if let cached = gainCache.withLock({ $0.value(for: model.path) }) { return cached }
            var request = URLRequest(url: url)
            request.assumesHTTP3Capable = true
            guard let text = try await HTTP.body(of: request, session: session, allowing: HTTP.githubFiles, limit: profileLimit),
                  let parsed = gains(in: String(decoding: text, as: UTF8.self))
            else { throw unreadProfile }
            gainCache.withLock { $0.set(parsed, for: model.path) }
            return parsed
        }
    }

    @concurrent
    public static func search(_ query: String, in models: [Model]) async -> [Model] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let isASCIIQuery = query.utf8.allSatisfy { $0 < 0x80 }
        let needle = isASCIIQuery ? query.utf8.map { $0 >= 65 && $0 <= 90 ? $0 | 0x20 : $0 } : []
        var matches: [Model] = []
        matches.reserveCapacity(min(shown, models.count))
        for model in models {
            let hit: Bool
            if isASCIIQuery, model.name.utf8.allSatisfy({ $0 < 0x80 }) {
                hit = containsASCII(model.name, needle: needle)
            } else {
                hit = model.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            if hit {
                matches.append(model)
                if matches.count == shown { break }
            }
        }
        return matches
    }

    private static func containsASCII(_ text: String, needle: [UInt8]) -> Bool {
        let utf8 = text.utf8
        let needleCount = needle.count
        let textCount = utf8.count
        guard needleCount <= textCount else { return false }
        let first = needle[0]
        var start = utf8.startIndex
        var remaining = textCount
        while remaining >= needleCount {
            var byte = utf8[start]
            if byte >= 65, byte <= 90 { byte |= 0x20 }
            if byte == first {
                var i = utf8.index(after: start)
                var j = 1
                var matched = true
                while j < needleCount {
                    var next = utf8[i]
                    if next >= 65, next <= 90 { next |= 0x20 }
                    if next != needle[j] {
                        matched = false
                        break
                    }
                    utf8.formIndex(after: &i)
                    j += 1
                }
                if matched { return true }
            }
            utf8.formIndex(after: &start)
            remaining -= 1
        }
        return false
    }

    private static func kept(in file: URL) -> [Model]? {
        guard let list = try? Data(contentsOf: file) else { return nil }
        let kept = models(in: list)
        return kept.count >= minModels ? kept : nil
    }

    /// Only under `results`, as the path comes from the list
    private static func validatedURL(for path: String) throws -> URL {
        guard let url = URL(string: "https://\(HTTP.githubFiles)\(path)"), url.standardized.path(percentEncoded: true).hasPrefix(results) else {
            throw YTMError.blocked
        }
        return url
    }

    /// Paths may hold round brackets
    static func models(in list: Data) -> [Model] {
        String(decoding: list, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("- ["), line.hasSuffix(")"), let split = line.range(of: "](./") else { return nil }
            let name = line[line.index(line.startIndex, offsetBy: 3)..<split.lowerBound]
            let path = line[split.upperBound..<line.index(before: line.endIndex)]
            // Source, rig and model, checked decoded as the server decodes dots
            guard !name.isEmpty,
                  !path.utf8.contains(where: { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "?") || $0 == UInt8(ascii: "#") })
            else { return nil }
            if path.utf8.contains(UInt8(ascii: "%")) {
                guard let unescaped = path.removingPercentEncoding, isValidThreePartPath(unescaped) else { return nil }
            } else {
                guard isValidThreePartPath(path) else { return nil }
            }
            return Model(name: String(name), path: String(path))
        }
    }

    private static func isValidThreePartPath(_ path: some StringProtocol) -> Bool {
        let utf8 = path.utf8
        var parts = 0
        var partStart = utf8.startIndex
        var cursor = utf8.startIndex
        while true {
            let atEnd = cursor == utf8.endIndex
            if atEnd || utf8[cursor] == UInt8(ascii: "/") {
                let len = utf8.distance(from: partStart, to: cursor)
                if len == 0 { return false }
                if len == 1, utf8[partStart] == UInt8(ascii: ".") { return false }
                if len == 2, utf8[partStart] == UInt8(ascii: "."), utf8[utf8.index(after: partStart)] == UInt8(ascii: ".") {
                    return false
                }
                parts += 1
                if parts > 3 { return false }
                if atEnd { break }
                utf8.formIndex(after: &cursor)
                partStart = cursor
                continue
            }
            utf8.formIndex(after: &cursor)
        }
        return parts == 3
    }

    /// Octave-wide peaks on Lily's bands, preamp left to the sound unit
    static func gains(in text: String) -> [Float]? {
        let bands = Settings.equaliserFrequencies
        var gains: [Float] = []
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("Filter") {
            let words = line.split(separator: " ")
            guard words.count == 12, words[2] == "ON", words[3] == "PK", gains.count < bands.count,
                  Float(words[5]) == bands[gains.count], let gain = Float(words[8]), gain.isFinite,
                  let q = Float(words[11]), abs(q - 1.41) < 0.01
            else { return nil }
            gains.append(gain)
        }
        return gains.count == bands.count ? gains : nil
    }
}
