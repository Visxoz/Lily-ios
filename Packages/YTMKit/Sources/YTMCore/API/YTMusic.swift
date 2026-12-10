import Foundation

/// Stateless apart from caches, so one instance is shared.
public final class YTMusic: Sendable {
    public static let shared = YTMusic()

    public let auth: GoogleAuth
    let innerTube: InnerTube
    let store: FileStore
    let homePrefetch = HomePrefetch()
    let apiCache = APICache()
    /// The caller keeps them to the account signed in
    public let pages: PageStore

    public init(auth: GoogleAuth = .shared, store: FileStore = .shared, pages: PageStore = .shared) {
        self.auth = auth
        self.store = store
        self.pages = pages
        innerTube = InnerTube(auth: auth, store: store)
    }

    public func setContentLocale(language: String?, region: String?) -> (language: Bool, region: Bool) {
        let changed = innerTube.setLocale(ContentLocale(language: language, region: region))
        if changed.language || changed.region {
            homePrefetch.clear()
            apiCache.clearAccountState()
        }
        return changed
    }

    /// Warms artwork hosts at launch, plus www.youtube.com when signed in, so first art and account calls skip the handshake
    @concurrent
    public static func preconnect() async {
        let targets = [
            ("https://yt3.googleusercontent.com/generate_204", HTTP.media),
            ("https://lh3.googleusercontent.com/generate_204", HTTP.media),
        ]
        await withTaskGroup(of: Void.self) { group in
            for (address, session) in targets {
                guard let url = URL(string: address) else { continue }
                let request = preconnectRequest(url)
                group.addTask { _ = try? await HTTP.data(for: request, session: session) }
            }
            if await GoogleAuth.shared.isSignedIn, let url = URL(string: "https://www.youtube.com/generate_204") {
                let request = preconnectRequest(url)
                group.addTask { _ = try? await HTTP.data(for: request, session: HTTP.api) }
            }
        }
    }

    static func preconnectRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.allowsConstrainedNetworkAccess = false
        request.assumesHTTP3Capable = true
        return request
    }
}
