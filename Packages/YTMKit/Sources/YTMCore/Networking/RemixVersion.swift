import Foundation
import Synchronization

/// Keeps WEB_REMIX's client version fresh from music.youtube.com daily, as YouTube turns away ones that fall behind
enum RemixVersion {
    private struct State {
        /// Newer than the built-in one
        var fresh: String?
        var checked: Date?
        var seeded = false
        var checking = false
    }

    struct Saved: Codable, Sendable {
        let value: String
        let checked: Date
    }

    private static let state = Mutex(State())
    private static let checkEvery: TimeInterval = 24 * 60 * 60
    /// Keeps the check clear of launch's own requests
    private static let checkDelay: Duration = .seconds(60)
    /// The ytcfg sits in the page's head, far inside this
    static let pageLimit = 2 << 20
    private static let key = Array(#""INNERTUBE_CLIENT_VERSION":""#.utf8)
    private static let maxLength = 24

    static var current: String? { state.withLock { $0.fresh } }

    /// Reads the last run's version once, before the first request sends one, blocks so never on the main actor
    static func seedIfNeeded(store: FileStore) {
        guard !state.withLock({ $0.seeded }) else { return }
        let saved = store.load(Saved.self, from: .clientVersion)
        state.withLock { state in
            guard !state.seeded else { return }
            state.seeded = true
            guard let saved else { return }
            state.fresh = adopted(saved.value, over: state.fresh)
            state.checked = max(state.checked ?? saved.checked, saved.checked)
        }
    }

    /// Checks the page in the background when the last check is a day old
    static func checkIfDue(store: FileStore) {
        let start = state.withLock { state in
            guard !state.checking, !isRecent(state.checked) else { return false }
            state.checking = true
            return true
        }
        guard start else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: checkDelay)
            // The visitor fallback's page may have answered it meanwhile
            guard state.withLock({ $0.checking }) else { return }
            switch await fetch() {
            case .answered(let found): learn(found, store: store)
            case .unreached: state.withLock { $0.checking = false }
            }
        }
    }

    /// Keeps `found` if newer and ends the day's check, saved even when unchanged. Seeds first, as the visitor fallback can beat any request
    static func learn(_ found: String?, store: FileStore) {
        seedIfNeeded(store: store)
        let saved = state.withLock { state in
            state.checking = false
            state.checked = .now
            if let found { state.fresh = adopted(found, over: state.fresh) }
            return Saved(value: state.fresh ?? ClientProfile.webRemix.builtVersion, checked: .now)
        }
        store.save(saved, to: .clientVersion)
    }

    /// Under a day old, a date ahead of the clock counts as stale
    static func isRecent(_ checked: Date?) -> Bool {
        guard let age = checked.map({ -$0.timeIntervalSinceNow }) else { return false }
        return age >= 0 && age < checkEvery
    }

    private enum FetchOutcome {
        case answered(String?)
        /// Offline, timed out or kept off this link, so the day's check is still to do
        case unreached
    }

    /// Reads the page only as far as the version, keeping enough tail for a key or value split across chunks
    private static func fetch() async -> FetchOutcome {
        do {
            let found = try await MotionLookup.scan(
                HTTP.chunks(for: VisitorData.homePage(allowsConstrained: false), limit: pageLimit),
                overlap: key.count + maxLength, limit: pageLimit
            ) { window, _ in
                find(in: window)
            }
            return .answered(found)
        } catch let error as YTMError where error.kind == .network {
            return .unreached
        } catch {
            return .answered(nil)
        }
    }

    /// The ytcfg's `INNERTUBE_CLIENT_VERSION`, once its closing quote is in
    static func find(in page: some Collection<UInt8>) -> String? {
        guard let start = page.firstRange(of: key)?.upperBound else { return nil }
        let rest = page[start..<(page.index(start, offsetBy: maxLength + 1, limitedBy: page.endIndex) ?? page.endIndex)]
        guard let end = rest.firstIndex(of: UInt8(ascii: "\"")) else { return nil }
        return String(decoding: rest[..<end], as: UTF8.self)
    }

    /// `found` when it's plausible and newer than `fresh`, or the built-in one, else `fresh`
    static func adopted(_ found: String, over fresh: String?) -> String? {
        isValid(found) && isNewer(found, than: fresh ?? ClientProfile.webRemix.builtVersion) ? found : fresh
    }

    /// Four dotted runs of ASCII digits with the built-in's major, so nothing odd ever lands in a header
    static func isValid(_ version: String) -> Bool {
        let parts = version.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        let major = ClientProfile.webRemix.builtVersion.utf8.prefix { $0 != UInt8(ascii: ".") }
        guard (7...maxLength).contains(version.utf8.count), parts.count == 4, parts[0].elementsEqual(major) else { return false }
        return parts.allSatisfy { part in
            (1...10).contains(part.count) && part.allSatisfy { byte in byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
        }
    }

    /// Part by part as numbers, so `.10` beats `.9`
    static func isNewer(_ version: String, than other: String) -> Bool {
        let parts = { (version: String) in version.split(separator: ".").map { UInt64($0) ?? 0 } }
        return parts(other).lexicographicallyPrecedes(parts(version))
    }
}
