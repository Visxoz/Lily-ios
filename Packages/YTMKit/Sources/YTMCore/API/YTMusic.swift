import Foundation

/// Stateless apart from caches, so one instance is shared.
public final class YTMusic: Sendable {
    public static let shared = YTMusic()

    public let auth: GoogleAuth
    let innerTube: InnerTube
    let store: FileStore
    /// Pages as they last loaded whole, which the caller keeps to the account signed in
    public let pages: PageStore

    public init(auth: GoogleAuth = .shared, store: FileStore = .shared, pages: PageStore = .shared) {
        self.auth = auth
        self.store = store
        self.pages = pages
        innerTube = InnerTube(auth: auth, store: store)
    }
}
