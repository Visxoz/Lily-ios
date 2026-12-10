import Foundation
import os

/// This build's version, and whether GitHub has a newer release of Lily.
public enum AppRelease {
    /// Cached release check persisted under Caches so launches within a day cost zero wire bytes
    struct CachedCheck: Codable, Sendable {
        var etag: String?
        var checkedAt: Date
        var latestTag: String?
    }

    /// Nil outside the app, as in ytmcheck.
    public static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    private static let repository = "Visxoz/Lily-ios"
    /// The latest release's page, and its IPA, which GitHub redirects to the newest.
    public static let page = URL(string: "https://github.com/\(repository)/releases/latest")
    public static let ipa = "https://github.com/\(repository)/releases/latest/download/Lily.ipa"
    private static let latest = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")
    private static let freshFor: TimeInterval = 24 * 60 * 60
    private static var cacheFile: URL { URL.cachesDirectory.appending(path: "app-release.json", directoryHint: .notDirectory) }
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
        let cached = (try? Data(contentsOf: cacheFile)).flatMap { try? JSONDecoder().decode(CachedCheck.self, from: $0) }
        if let cached {
            let age = now.timeIntervalSince(cached.checkedAt)
            if age >= 0, age < freshFor {
                return cached.latestTag.map { isNewer($0, than: version) } ?? false
            }
        }
        guard let latest else { return false }
        var request = URLRequest(url: latest)
        // Update checks are opportunistic, so stay off constrained networks
        request.allowsConstrainedNetworkAccess = false
        let etag = cached?.latestTag == nil ? nil : cached?.etag
        guard let answer = try? await HTTP.conditionalData(for: request, etag: etag, session: session) else {
            return false
        }
        let freshEtag: (HTTPURLResponse) -> String? = { response in
            response.value(forHTTPHeaderField: "ETag").flatMap { ETagStore.isValid($0) ? $0 : nil }
        }
        switch answer {
        case .notModified(let response):
            guard let tag = cached?.latestTag else { return false }
            let updated = CachedCheck(
                etag: freshEtag(response) ?? cached?.etag,
                checkedAt: now,
                latestTag: tag
            )
            save(updated, to: cacheFile)
            return isNewer(tag, than: version)
        case .modified(let data, let response):
            guard let tag = (try? JSON(data: data))?["tag_name"].string else { return false }
            let updated = CachedCheck(
                etag: freshEtag(response),
                checkedAt: now,
                latestTag: tag
            )
            save(updated, to: cacheFile)
            return isNewer(tag, than: version)
        }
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
