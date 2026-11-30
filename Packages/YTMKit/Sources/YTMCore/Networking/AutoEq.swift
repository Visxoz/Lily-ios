import Foundation
import os

/// AutoEq's headphone corrections, each model's top-ranked measurement
public enum AutoEq {
    public struct Model: Hashable, Sendable {
        public let name: String
        /// Under `results`, percent-encoded
        let path: String
    }

    /// Outside the shared allowlist, like the AI artists list
    private static let host = "raw.githubusercontent.com"
    private static let results = "/jaakkopasanen/AutoEq/master/results/"
    /// AutoEq adds models rarely
    private static let freshFor: Duration = .seconds(7 * 24 * 60 * 60)
    /// About eight times the list today
    private static let listLimit = 4 << 20
    /// A correction is under 500 bytes
    private static let profileLimit = 16 << 10
    /// Fewer means a cut-off answer
    private static let minModels = 1_000
    /// Few enough to lay out at once
    private static let shown = 50
    private static var file: URL { URL.cachesDirectory.appending(path: "autoeq.md", directoryHint: .notDirectory) }
    private static let unreadList = YTMError(.parse, String(localized: "AutoEq's list of headphones couldn't be read."))
    private static let unreadProfile = YTMError(.parse, String(localized: "AutoEq's correction for these headphones couldn't be read."))
    private static let log = Logger(subsystem: "Lily", category: "AutoEq")

    /// A copy under a week old, else a fresh one, else any copy
    @concurrent
    public static func models() async throws -> [Model] {
        if file.timeLeft(under: freshFor) > .zero, let kept = kept() { return kept }
        do {
            let list = try await fetch(results + "README.md", limit: listLimit, unread: unreadList)
            let fetched = models(in: list)
            guard fetched.count >= minModels else { throw unreadList }
            file.save(list, log: log)
            return fetched
        } catch {
            if let kept = kept() { return kept }
            throw error
        }
    }

    /// Ten gains in dB, one per band
    @concurrent
    public static func gains(of model: Model) async throws -> [Float] {
        let folder = model.path.split(separator: "/").last ?? ""
        let text = try await fetch("\(results)\(model.path)/\(folder)%20FixedBandEQ.txt", limit: profileLimit, unread: unreadProfile)
        guard let gains = gains(in: String(decoding: text, as: UTF8.self)) else { throw unreadProfile }
        return gains
    }

    /// Ignoring case and accents
    @concurrent
    public static func search(_ query: String, in models: [Model]) async -> [Model] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        return Array(models.lazy.filter { $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }.prefix(shown))
    }

    private static func kept() -> [Model]? {
        guard let list = try? Data(contentsOf: file) else { return nil }
        let kept = models(in: list)
        return kept.count >= minModels ? kept : nil
    }

    /// Only under `results`, as the path comes from the list
    private static func fetch(_ path: String, limit: Int, unread: YTMError) async throws -> Data {
        guard let url = URL(string: "https://\(host)\(path)"), url.standardized.path(percentEncoded: true).hasPrefix(results) else {
            throw YTMError.blocked
        }
        guard let body = try await HTTP.body(of: url, allowing: host, limit: limit) else { throw unread }
        return body
    }

    /// Paths may hold round brackets
    static func models(in list: Data) -> [Model] {
        String(decoding: list, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix("- ["), line.hasSuffix(")"), let split = line.range(of: "](./") else { return nil }
            let name = line[line.index(line.startIndex, offsetBy: 3)..<split.lowerBound]
            let path = line[split.upperBound..<line.index(before: line.endIndex)]
            // Source, rig and model, checked decoded as the server decodes dots
            guard !name.isEmpty, !path.contains(where: { $0 == " " || $0 == "?" || $0 == "#" }),
                  let parts = path.removingPercentEncoding?.split(separator: "/", omittingEmptySubsequences: false),
                  parts.count == 3, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
            else { return nil }
            return Model(name: String(name), path: String(path))
        }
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
