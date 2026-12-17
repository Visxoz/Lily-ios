import Foundation
import Synchronization

/// Stateless apart from caches, so one instance is shared.
public final class YTMusic: Sendable {
    public static let shared = YTMusic()

    public let auth: GoogleAuth
    let innerTube: InnerTube
    let store: FileStore
    let homePrefetch = HomePrefetch()
    private let cache = Mutex(APICache())
    var apiCache: APICache { cache.withLock { $0 } }

    /// Late replies can only reach the old cache and its waiters
    func clearAccountState() {
        cache.withLock { $0 = APICache() }
    }

    /// The caller keeps them to the account signed in
    public let pages: PageStore

    public convenience init(auth: GoogleAuth = .shared, store: FileStore = .shared, pages: PageStore = .shared) {
        self.init(auth: auth, store: store, pages: pages, session: HTTP.api)
    }

    init(auth: GoogleAuth, store: FileStore, pages: PageStore, session: URLSession) {
        self.auth = auth
        self.store = store
        self.pages = pages
        innerTube = InnerTube(auth: auth, store: store, session: session)
    }

    public func setContentLocale(language: String?, region: String?) -> (language: Bool, region: Bool) {
        let changed = innerTube.setLocale(ContentLocale(language: language, region: region))
        if changed.language || changed.region {
            homePrefetch.clear()
            clearAccountState()
        }
        return changed
    }

    /// Signed-out Home shows album covers alongside video thumbnails.
    static func artworkHosts(signedIn: Bool) -> [String] {
        signedIn
            ? ["yt3.googleusercontent.com", "lh3.googleusercontent.com"]
            : ["yt3.googleusercontent.com", "lh3.googleusercontent.com", "i.ytimg.com"]
    }

    /// Give Home's first covers a head start while their shelves are on the way.
    @concurrent
    public static func preconnect(signedIn: Bool? = nil) async {
        let signedIn = if let signedIn { signedIn } else { await GoogleAuth.shared.isSignedIn }
        await withTaskGroup(of: Void.self) { group in
            for host in artworkHosts(signedIn: signedIn) {
                guard let url = URL(string: "https://\(host)/generate_204") else { continue }
                let request = preconnectRequest(url)
                _ = group.addTaskUnlessCancelled { _ = try? await HTTP.data(for: request, session: HTTP.media, limit: 0) }
            }
        }
    }

    static func preconnectRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.allowsConstrainedNetworkAccess = false
        request.allowsExpensiveNetworkAccess = false
        request.timeoutInterval = 3
        request.assumesHTTP3Capable = true
        return request
    }
}
