import Foundation

public enum StoreFile: String, Sendable {
    case settings, session, history, searches, home, visitor
    /// Per-track position and stream delta paired with `session.json` by batch UUID
    case sessionState = "session-state"
    case recentHistory = "history-recent"
    /// Plays Last.fm and ListenBrainz have yet to take.
    case scrobbles, listens
    /// The Premium path's trimmed player script.
    case player
    /// Player versions this build can't read, so broken base.js files aren't refetched
    case playerUnreadable = "player-unreadable"
    case downloads
    /// Songs finished since `downloads.json` was written, tied to it by batch UUID
    case recentDownloads = "downloads-recent"
    /// Library as it last loaded, for the account signed in.
    case library
    /// The account's library artists, a cache aged by the file's date
    case libraryArtists = "library-artists"
    /// Lyrics sources and timing set by hand, per song
    case lyrics
    /// In a settings backup only when ticked
    case replay
    /// Listens since `replay.json` was last written whole, paired with it by batch UUID
    case recentReplay = "replay-recent"
    /// For the account signed in
    case radar
    /// Where episodes were left and each show's speed
    case episodes
    /// The user's own files, per phone
    case files
    /// SponsorBlock's parts of videos played or downloaded
    case segments
    /// Versions picked by hand to play in songs' places
    case versions
    /// Automix's analyses per file played
    case automix
    /// Those used since `automix.json` was last written whole
    case recentAutomix = "automix-recent"
    /// Playlists and saved albums kept on the phone for when signed out
    case locals
    /// Ratings made offline that YouTube has yet to take, tied to the phone's own logins
    case ratings
    /// WEB_REMIX's client version the daily check last found
    case clientVersion = "client-version"

    /// The files list, out as its copies are so a restore never brings it back without them, caches made again, and
    /// the player's script and the session, so a backup holds neither code the app runs nor stream URLs
    var leftOutOfBackups: Bool {
        switch self {
        case .files, .automix, .recentAutomix, .player, .playerUnreadable, .libraryArtists, .clientVersion, .session, .sessionState, .ratings: true
        default: false
        }
    }

    /// The small file of what's new since this one was written whole
    var recent: StoreFile? {
        switch self {
        case .history: .recentHistory
        case .downloads: .recentDownloads
        case .replay: .recentReplay
        default: nil
        }
    }
}
