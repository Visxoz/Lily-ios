import Foundation

public struct Account: Codable, Hashable, Sendable {
    public var name: String
    public var handle: String?
    public var photo: String?

    public init(name: String, handle: String? = nil, photo: String? = nil) {
        self.name = name
        self.handle = handle
        self.photo = photo
    }
}

/// A channel the signed-in Google account can act as.
public struct AccountChannel: Hashable, Sendable, Identifiable {
    public let account: Account
    /// The brand channel's page ID, nil for the login's own channel
    public let page: String?

    public var id: String { page ?? "" }
}
