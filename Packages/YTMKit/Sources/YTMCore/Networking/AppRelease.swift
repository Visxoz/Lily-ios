import Foundation
import os

/// This build's version, and whether GitHub has a newer release of Lily.
public enum AppRelease {
    /// Cached release check persisted under Caches so launches within a day cost zero wire bytes
    struct CachedCheck: Codable, Sendable {
        var etag: String?
        var checkedAt: Date
        var latestTag: String?
        /// The release's Markdown body, optional so caches from before it still decode
        var notes: String?
    }

    /// Nil outside the app, as in ytmcheck.
    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    private static let repository = "Visxoz/Lily-ios"
    /// The latest release's page, and its IPA, which GitHub redirects to the newest.
    public static let page = URL(string: "https://github.com/\(repository)/releases/latest")
    public static let ipa = "https://github.com/\(repository)/releases/latest/download/Lily.ipa"
    private struct CheckKey: Hashable, Sendable {
        let version: String
        let cacheFile: URL
    }

    private static let latest = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
    private static let freshFor: TimeInterval = 24 * 60 * 60
    private static var cacheFile: URL { URL.cachesDirectory.appending(path: "app-release.json", directoryHint: .notDirectory) }
    private static let checks = Joined<CheckKey, Bool>()
    private static let log = Logger(subsystem: "Lily", category: "AppRelease")

    /// False on any failure, as a missed update matters less than a false one.
    @concurrent
    public static func hasUpdate() async -> Bool {
        guard let version else { return false }
        return await hasUpdate(current: version, cacheFile: cacheFile, session: HTTP.api, now: .now)
    }

    @concurrent
    static func hasUpdate(
        current version: String, cacheFile: URL, session: URLSession = HTTP.api, now: Date = .now
    ) async -> Bool {
        if let fresh = freshResult(cachedCheck(at: cacheFile), version: version, now: now) { return fresh }
        let key = CheckKey(version: version, cacheFile: cacheFile.standardizedFileURL)
        return (try? await checks.value(for: key) {
            // Another caller may have refreshed the cache while we joined, one read serves both checks
            let cached = cachedCheck(at: cacheFile)
            if let fresh = freshResult(cached, version: version, now: now) { return fresh }
            guard let latest else { return false }
            var request = URLRequest(url: latest)
            // Update checks are opportunistic, so stay off constrained networks
            request.allowsConstrainedNetworkAccess = false
            request.assumesHTTP3Capable = true
            // A cache from before notes were kept fetches the body once
            let etag = cached?.latestTag == nil || cached?.notes == nil ? nil : cached?.etag
            guard let answer = try? await HTTP.conditionalData(for: request, etag: etag, session: session) else {
                return false
            }
            let tag: String
            let notes: String?
            let freshEtag: String?
            switch answer {
            case .notModified(let response):
                guard let known = cached?.latestTag else { return false }
                tag = known
                notes = cached?.notes
                freshEtag = ETagStore.etag(of: response) ?? cached?.etag
            case .modified(let data, let response):
                guard let json = try? JSON(data: data), let found = json["tag_name"].string else { return false }
                tag = found
                notes = json["body"].string ?? ""
                freshEtag = ETagStore.etag(of: response)
            }
            save(CachedCheck(etag: freshEtag, checkedAt: now, latestTag: tag, notes: notes), to: cacheFile)
            return isNewer(tag, than: version)
        }) ?? false
    }

    private static func freshResult(_ cached: CachedCheck?, version: String, now: Date) -> Bool? {
        guard let cached else { return nil }
        let age = now.timeIntervalSince(cached.checkedAt)
        guard age >= 0, age < freshFor else { return nil }
        return cached.latestTag.map { isNewer($0, than: version) } ?? false
    }

    /// The latest release's version and notes, from the last check's cache, nil without any.
    @concurrent
    public static func notes() async -> (version: String, text: String)? {
        notes(cacheFile: cacheFile)
    }

    static func notes(cacheFile: URL) -> (version: String, text: String)? {
        guard let cached = cachedCheck(at: cacheFile), let tag = cached.latestTag,
              let text = cached.notes.map(readableNotes), !text.isEmpty
        else { return nil }
        return (String(tag.trimmingPrefix("v")), text)
    }

    /// Cut at the install steps and without HTML lines (the banner and buttons), which only GitHub's page needs.
    static func readableNotes(_ body: String) -> String {
        // Notes edited on GitHub's site come back with CRLFs
        let body = body.replacing("\r\n", with: "\n")
        let head = body.range(of: "\n## Install").map { body[..<$0.lowerBound] } ?? body[...]
        return head.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("<") }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Split at their headings, with bullets as dots and links kept only to the web
    public static func sections(of notes: String) -> [(heading: String?, body: AttributedString)] {
        notes.split(separator: "\n## ").enumerated().map { index, part in
            // Only the first part can be text before any heading
            let headed = index > 0 || part.hasPrefix("## ")
            let lines = part.trimmingPrefix("## ").split(separator: "\n", maxSplits: headed ? 1 : 0)
            let text = (headed ? lines.dropFirst() : lines[...]).joined()
                .replacing(#/(?m)^- /#, with: "• ")
                // Bracketed, as inline Markdown leaves a bare address as text, not one already a link's target
                .replacing(#/(^|[^(<\[])(https?://[^\s<>()]+[^\s<>().,;:!?])/#) { "\($0.1)<\($0.2)>" }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let parsed = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(text)
            let body = parsed.transformingAttributes(\.link) { link in
                if let url = link.value, !["https", "http"].contains(url.scheme?.lowercased()) { link.value = nil }
            }
            return (headed ? lines.first.map(String.init) : nil, body)
        }
    }

    private static func cachedCheck(at file: URL) -> CachedCheck? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(CachedCheck.self, from: $0) }
    }

    private static func save(_ state: CachedCheck, to file: URL) {
        guard let encoded = try? JSONEncoder().encode(state) else { return }
        file.save(encoded, log: log)
    }

    /// Tags are "v1.0.4"; compared number by number, so 1.0.10 is after 1.0.9.
    static func isNewer(_ tag: String, than version: String) -> Bool {
        tag.trimmingPrefix("v").compare(version, options: .numeric) == .orderedDescending
    }
}
