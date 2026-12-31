import Foundation

public enum RepeatMode: String, Codable, CaseIterable, Sendable {
    case off, all, one
}

/// Smart shuffle mixes recommended songs in; it is a kind of shuffle, so it goes off with it.
public enum ShuffleMode: String, Codable, Sendable {
    case off, on, smart
}

/// How tracks are evened out: Normal to YouTube's reference loudness, Quiet 6 dB under it, as Spotify's Quiet
/// sits under its Normal.
public enum Normalise: String, Codable, CaseIterable, Sendable {
    case off, quiet, normal
}

/// System is Light or Black as the phone's appearance is.
public enum Look: String, Codable, Sendable {
    case dark, light, black, system
}

/// Moving art: a song's Spotify Canvas, or its album's Apple Music cover.
public enum AnimatedArt: String, Codable, Sendable {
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
    case none, playNext, addToQueue, like, saveToPlaylist, download

    public var name: String {
        switch self {
        case .none: String(localized: "Nothing")
        case .playNext: String(localized: "Play next")
        case .addToQueue: String(localized: "Add to queue")
        case .like: String(localized: "Like")
        case .saveToPlaylist: String(localized: "Save to playlist")
        case .download: String(localized: "Download")
        }
    }
}

/// A Library list's order, Recently added being YouTube's own
public enum LibrarySort: String, Codable, CaseIterable, Sendable {
    case added, title, artist, year, album, duration

    /// What a playlist's or album's songs offer, Default being its own order
    public static let listSorts: [LibrarySort] = [.added, .title, .artist, .album, .duration]
    /// Card grids only have titles to sort by, Default keeping their own order
    public static let cardSorts: [LibrarySort] = [.added, .title]

    public var name: String {
        switch self {
        case .added: String(localized: "Recently added")
        case .title: String(localized: "A to Z")
        case .artist: String(localized: "Artist")
        case .year: String(localized: "Release year")
        case .album: String(localized: "Album")
        case .duration: String(localized: "Duration")
        }
    }

    /// On a playlist or album, whose own order isn't when its songs were added
    public var listName: String {
        self == .added ? String(localized: "Default") : name
    }
}

/// A playlist's or album's song order, kept only when not its own
public struct ListSort: Codable, Hashable, Sendable {
    public let id: String
    public let by: LibrarySort
    public let reversed: Bool

    /// Nil or Default in place of an order this view doesn't offer, so its menu and rows agree
    public func clamped(to allowed: [LibrarySort]) -> ListSort? {
        let kept = allowed.contains(by) ? by : .added
        guard kept != .added || reversed else { return nil }
        return ListSort(id: id, by: kept, reversed: reversed)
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
public enum LibraryLayout: String, Codable, Sendable {
    case grid, compact, list
}

/// The tab Lily opens on, one of the tab bar's pages
public enum StartTab: String, Codable, CaseIterable, Sendable {
    case home, explore, library, history
}

/// Where the screen stays on while music plays, both meaning anywhere in Now Playing
public enum KeepAwake: String, Codable, Sendable {
    case never, player, lyrics, both
}

/// A speed Settings offers with the pitch moving along
public enum SpeedPreset: CaseIterable, Sendable {
    case slowed, slowedReverb, spedUp, nightcore

    var speed: Double {
        switch self {
        case .slowed, .slowedReverb: 0.8
        case .spedUp: 1.2
        case .nightcore: 1.3
        }
    }

    public var name: String {
        switch self {
        case .slowed: String(localized: "Slowed")
        case .slowedReverb: String(localized: "Slowed + reverb")
        case .spedUp: String(localized: "Sped up")
        case .nightcore: String(localized: "Nightcore")
        }
    }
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

/// How much of each side's bass is fed into the other, weakest first
public enum Crossfeed: String, Codable, CaseIterable, Sendable {
    case off, light, medium, strong

    public var name: String {
        switch self {
        case .off: String(localized: "Off")
        // Own keys, as the theme's "Light" translates as a colour
        case .light: String(localized: "crossfeed.light", defaultValue: "Light", comment: "Crossfeed strength")
        case .medium: String(localized: "crossfeed.medium", defaultValue: "Medium", comment: "Crossfeed strength")
        case .strong: String(localized: "crossfeed.strong", defaultValue: "Strong", comment: "Crossfeed strength")
        }
    }
}

/// How a crossfade trades one song's level for the next's
public enum CrossfadeCurve: String, Codable, CaseIterable, Sendable {
    case equalPower = "equalpower"
    case linear, smooth

    public var name: String {
        switch self {
        case .equalPower: String(localized: "Equal power")
        case .linear: String(localized: "Linear")
        case .smooth: String(localized: "Smooth")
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
public enum DiscordDisplayStyle: String, Codable, Sendable {
    case song
    case artist
    case app
    case youtubeMusic
}

/// Presence status sent to Discord while Lily is connected
public enum DiscordStatus: String, Codable, Sendable {
    case online
    case idle
    case dnd
}
