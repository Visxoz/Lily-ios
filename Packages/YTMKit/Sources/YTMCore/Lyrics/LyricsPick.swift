import Foundation

/// Where a song's lyrics may be chosen from by hand, raw values besides YouTube's being the hub's names
public enum LyricsSource: String, CaseIterable, Codable, Sendable {
    case youtube
    case betterLyrics = "golyrics"
    case spicyLyrics = "spicy"
    case lrcRed = "binimum"
    case qqMusic = "qq"
    case kugou, lrclib

    public var name: String {
        switch self {
        case .youtube: "YouTube"
        case .betterLyrics: "Better Lyrics"
        case .spicyLyrics: "Spicy Lyrics"
        case .lrcRed: "lrc.red"
        case .qqMusic: "QQ Music"
        case .kugou: "KuGou"
        case .lrclib: "LRCLIB"
        }
    }

    /// The sites only the hub asks
    static let hubOnly: Set<LyricsSource> = [.betterLyrics, .spicyLyrics, .qqMusic]
}

/// A song's lyrics source and timing, as set by hand
public struct LyricsPick: Codable, Equatable, Sendable {
    /// Five seconds either way
    public static let maxTenths = 50

    /// Nil chooses automatically
    public var source: LyricsSource?
    /// How far the lines move later, earlier below zero, in tenths of a second so steps add up exactly
    public var tenths: Int

    public init(source: LyricsSource? = nil, tenths: Int = 0) {
        self.source = source
        self.tenths = tenths
    }

    public var seconds: Double { Double(tenths) / 10 }
}

/// Each song's pick by video ID, the most recently set first
public struct LyricsPicks: Codable, Sendable {
    static let limit = 300

    private struct Song: Codable, Sendable {
        let id: String
        var pick: LyricsPick
    }

    private var songs: [Song] = []

    public init() {}

    /// Setting one moves it first, and one set back to automatic and on time is dropped
    public subscript(id: String) -> LyricsPick {
        get { songs.first { $0.id == id }?.pick ?? LyricsPick() }
        set {
            songs.removeAll { $0.id == id }
            guard newValue != LyricsPick() else { return }
            songs.insert(Song(id: id, pick: newValue), at: 0)
            if songs.count > Self.limit { songs.removeLast(songs.count - Self.limit) }
        }
    }
}
