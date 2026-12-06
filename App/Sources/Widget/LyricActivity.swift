import ActivityKit

/// The Live Activity showing the line being sung, updated by the app once a line
nonisolated struct LyricActivity: ActivityAttributes {
    nonisolated struct ContentState: Codable, Hashable, Sendable {
        var title: String
        var artist: String
        /// Nil before the first line, in a break, or without timed lyrics
        var line: String?
    }
}
