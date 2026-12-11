import Foundation

public enum RepeatMode: String, Codable, CaseIterable, Sendable {
    case off, all, one
}

/// Smart shuffle mixes recommended songs in; it is a kind of shuffle, so it goes off with it.
public enum ShuffleMode: String, Codable, CaseIterable, Sendable {
    case off, on, smart
}

/// How tracks are evened out: Normal to YouTube's reference loudness, Quiet 6 dB under it, as Spotify's Quiet
/// sits under its Normal.
public enum Normalise: String, Codable, CaseIterable, Sendable {
    case off, quiet, normal
}

/// System is Light or Black as the phone's appearance is.
public enum Look: String, Codable, CaseIterable, Sendable {
    case dark, light, black, system
}

/// Moving art: a song's Spotify Canvas, or its album's Apple Music cover.
public enum AnimatedArt: String, Codable, CaseIterable, Sendable {
    case on, wifi, off
}

/// Where each lyric line shows its translation, in the order the pill steps through them
public enum LyricsTranslation: String, Codable, Sendable {
    case off, under, only
}

/// The colour of active controls, in the order Settings offers them.
public enum Accent: String, Codable, CaseIterable, Sendable {
    case lily, red, orange, green, teal, blue, purple, pink, artwork

    /// As `0xRRGGBB`, or nil for the artwork's, which changes with the song.
    public var rgb: UInt32? {
        switch self {
        case .lily: 0xd65db1  // The orchid of Lily's icon
        case .red: 0xff0033  // YouTube Music's red
        case .orange: 0xff6a13
        case .green: 0x1db954
        case .teal: 0x00a89d
        case .blue: 0x3d7bff
        case .purple: 0x9b5cff
        case .pink: 0xf0458f
        case .artwork: nil
        }
    }

    public var name: String {
        switch self {
        case .lily: "Lily"
        case .red: String(localized: "Red")
        case .orange: String(localized: "Orange")
        case .green: String(localized: "Green")
        case .teal: String(localized: "Teal")
        case .blue: String(localized: "Blue")
        case .purple: String(localized: "Purple")
        case .pink: String(localized: "Pink")
        case .artwork: String(localized: "From the artwork")
        }
    }
}

/// The player's actions in the order its buttons show
public enum PlayerAction: String, Codable, CaseIterable, Sendable {
    case sleepTimer, airPlay, cast, lyrics, upNext, saveToPlaylist, pin, bestPart, goToArtist, goToAlbum, copyLink, share, block
}

/// What swiping a song row does
public enum SwipeAction: String, Codable, CaseIterable, Sendable {
    case none, playNext, addToQueue, like

    public var name: String {
        switch self {
        case .none: String(localized: "Nothing")
        case .playNext: String(localized: "Play next")
        case .addToQueue: String(localized: "Add to queue")
        case .like: String(localized: "Like")
        }
    }
}

/// A Library list's order, Recently added being YouTube's own
public enum LibrarySort: String, Codable, CaseIterable, Sendable {
    case added, title, artist, year

    public var name: String {
        switch self {
        case .added: String(localized: "Recently added")
        case .title: String(localized: "A to Z")
        case .artist: String(localized: "Artist")
        case .year: String(localized: "Release year")
        }
    }
}

/// Skip leaves explicit songs out of what plays as blocked artists are, Hide takes them off pages too
public enum ExplicitFilter: String, Codable, Sendable {
    case off, skip, hide
}

/// Whose new releases Explore shows, everyone's as YouTube lists them or the account's Library artists'
public enum NewReleases: String, Codable, CaseIterable, Sendable {
    case everyone, yourArtists

    public var name: String {
        switch self {
        case .everyone: String(localized: "Everyone")
        case .yourArtists: String(localized: "Your artists")
        }
    }
}

/// How Library draws its lists, compact and list cutting each preview short too
public enum LibraryLayout: String, Codable, CaseIterable, Sendable {
    case grid, compact, list
}

/// The tab Lily opens on, one of the tab bar's pages
public enum StartTab: String, Codable, CaseIterable, Sendable {
    case home, explore, library, history
}

/// Where the screen stays on while music plays, both meaning anywhere in Now Playing
public enum KeepAwake: String, Codable, CaseIterable, Sendable {
    case never, player, lyrics, both
}

/// Smallest space first
public enum Reverb: String, Codable, CaseIterable, Sendable {
    case off, room, hall, cathedral

    public var name: String {
        switch self {
        case .off: String(localized: "Off")
        case .room: String(localized: "Room")
        case .hall: String(localized: "Hall")
        case .cathedral: String(localized: "Cathedral")
        }
    }
}

/// Equaliser gains the user saved under a name of their own
public struct EqualiserPreset: Codable, Equatable, Sendable {
    public var name: String
    public var gains: [Float]

    public init(name: String, gains: [Float]) {
        self.name = name
        self.gains = gains
    }
}

/// What Discord shows next to Listening to on the profile
public enum DiscordDisplayStyle: String, Codable, CaseIterable, Sendable {
    case song
    case artist
    case app
    case youtubeMusic
}

/// Presence status sent to Discord while Lily is connected
public enum DiscordStatus: String, Codable, CaseIterable, Sendable {
    case online
    case idle
    case dnd
}
