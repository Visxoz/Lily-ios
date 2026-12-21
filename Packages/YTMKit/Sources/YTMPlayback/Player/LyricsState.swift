import Foundation
import YTMCore

/// Lyrics load only while `PlayerController.showsLyrics` is set.
public enum LyricsState: Equatable, Sendable {
    /// Not asked for yet, or nothing is playing.
    case idle
    case loading
    case unavailable
    case loaded(Lyrics)
    /// The sentence to show, such as "Couldn't load lyrics: You're offline."
    case failed(String)

    /// Asked for and not there, so nothing is on its way
    public var isMissing: Bool {
        switch self {
        case .unavailable, .failed: true
        case .idle, .loading, .loaded: false
        }
    }

    public var message: String? {
        switch self {
        case .idle: String(localized: "Play something to see its lyrics.")
        case .unavailable: String(localized: "Lyrics aren't available for this song.")
        case .failed(let message): message
        case .loading, .loaded: nil
        }
    }
}
