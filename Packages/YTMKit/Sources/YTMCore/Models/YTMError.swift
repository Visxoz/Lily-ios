import Foundation

/// A failure fit to show: a sentence, never a URL or cookie.
public struct YTMError: Error, Hashable, Sendable, CustomStringConvertible {
    /// `unavailable` is a refusal a retry won't change, as for a song taken down
    public enum Kind: String, Hashable, Sendable {
        case network, http, parse, unplayable, unavailable, notSignedIn, notFound, refused
    }

    public var kind: Kind
    public var message: String
    /// The HTTP status, when the failure was one.
    public var status: Int?
    /// A network policy stopped the request, so playback can try again without the warm-up's restrictions
    package var constrained = false
    /// Definitely offline (no route, data disallowed, or roaming off), so retrying is pointless
    package var definiteOffline = false
    /// The connection was still being lost after a retry, so a caller with its own second try needn't start over
    package var retried = false

    public init(_ kind: Kind, _ message: String, status: Int? = nil) {
        self.kind = kind
        self.message = message
        self.status = status
    }

    public var description: String { message }
}

/// The sentence to show for a failure: YTMCore's own words, or the system's.
public func sentence(for error: any Error) -> String {
    (error as? YTMError)?.message ?? error.localizedDescription
}
