import Foundation

/// Apple's 1:1 and 3:4 clips.
public enum MotionShape: String, Sendable, CaseIterable {
    case square, tall
}

/// A moving cover's master playlist, or a Canvas's or Tidal cover's one file, and a still of its first frame
struct MotionCover: Sendable {
    let video: URL
    let still: URL?
    /// Tried first where no metered network carries it, as Tidal offers
    var sharper: URL?
}

/// Where a song's clip in one shape comes from, named as its file, so songs sharing their album's cover play it on.
public struct MotionSource: Sendable {
    public let name: String
    let shape: MotionShape
    let track: Track
    public let canvas: Bool
}
