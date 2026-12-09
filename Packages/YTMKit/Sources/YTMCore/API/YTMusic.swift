import Foundation

/// Stateless apart from caches, so one instance is shared.
public final class YTMusic: Sendable {
    public static let shared = YTMusic()

    public let auth: GoogleAuth
    let innerTube: InnerTube
    let store: FileStore
    /// The caller keeps them to the account signed in
    public let pages: PageStore

    public init(auth: GoogleAuth = .shared, store: FileStore = .shared, pages: PageStore = .shared) {
        self.auth = auth
        self.store = store
        self.pages = pages
        innerTube = InnerTube(auth: auth, store: store)
    }

    @discardableResult
    public func setContentLocale(language: String?, region: String?) -> (languageChanged: Bool, regionChanged: Bool) {
        innerTube.setLocale(ContentLocale(language: language, region: region))
    }

    /// Opens the stream clients' and artwork hosts' connections at launch, each on the session that uses it, so the
    /// first tap and art skip the handshake
    @concurrent
    public static func preconnect() async {
        let targets = [
            ("https://www.youtube.com/generate_204", HTTP.api),
            ("https://lh3.googleusercontent.com/", HTTP.media),
            ("https://i.ytimg.com/", HTTP.media),
        ]
        await withTaskGroup(of: Void.self) { group in
            for (address, session) in targets {
                guard let url = URL(string: address) else { continue }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.httpMethod = "HEAD"
                group.addTask { _ = try? await HTTP.data(for: request, session: session) }
            }
        }
    }
}
