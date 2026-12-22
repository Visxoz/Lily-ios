import Foundation

/// Lyrics sources to pick by hand, raw values besides YouTube's are the hub's names
public enum LyricsSource: String, CaseIterable, Codable, Sendable {
    case youtube
    case betterLyrics = "golyrics"
    case spicyLyrics = "spicy"
    case lrcRed = "binimum"
    case qqMusic = "qq"
    case kugou, lrclib, netease, captions

    public var name: String {
        switch self {
        case .youtube: "YouTube"
        case .betterLyrics: "Better Lyrics"
        case .spicyLyrics: "Spicy Lyrics"
        case .lrcRed: "lrc.red"
        case .qqMusic: "QQ Music"
        case .kugou: "KuGou"
        case .lrclib: "LRCLIB"
        case .netease: "NetEase Cloud Music"
        case .captions: "YouTube captions"
        }
    }

    /// The sites only the hub asks
    static let hubOnly: Set<LyricsSource> = [.betterLyrics, .spicyLyrics, .qqMusic]

    /// What each site's lyrics carry as their source, YouTube's vary with who licensed them
    var credit: String { "Source: \(name)" }

    private static let byCredit: [String: LyricsSource] = Dictionary(uniqueKeysWithValues: allCases.map { ($0.credit, $0) })

    /// Whose `lyrics` are by their credit, nil for your file's
    public init?(of lyrics: Lyrics) {
        guard lyrics.source != Lyrics.fromFile else { return nil }
        self = Self.byCredit[lyrics.source] ?? .youtube
    }
}

/// A song's lyrics source and timing, as set by hand
public struct LyricsPick: Codable, Equatable, Sendable {
    /// Five seconds either way
    public static let maxTenths = 50

    /// Nil chooses automatically
    public var source: LyricsSource?
    /// Lines moved later, earlier below zero, in tenths so steps add up exactly
    public var tenths: Int
    /// Sites reported wrong for the song, which Automatic skips
    public var wrong: Set<LyricsSource>
    /// A search result picked by hand, by its ID at `source`
    public var record: String?

    public init(source: LyricsSource? = nil, tenths: Int = 0, wrong: Set<LyricsSource> = [], record: String? = nil) {
        self.source = source
        self.tenths = tenths
        self.wrong = wrong
        self.record = record
    }

    /// Older saves have no reports or records
    public init(from decoder: any Decoder) throws {
        let file = try decoder.container(keyedBy: CodingKeys.self)
        source = try file.decodeIfPresent(LyricsSource.self, forKey: .source)
        tenths = min(max(try file.decode(Int.self, forKey: .tenths), -Self.maxTenths), Self.maxTenths)
        wrong = try file.decodeIfPresent(Set<LyricsSource>.self, forKey: .wrong) ?? []
        record = try file.decodeIfPresent(String.self, forKey: .record)
    }

    public var seconds: Double { Double(tenths) / 10 }

    /// What it fetches, the timing aside
    public var untimed: LyricsPick { LyricsPick(source: source, wrong: wrong, record: record) }
}

/// Each song's pick by video ID, the most recently set first
public struct LyricsPicks: Codable, Equatable, Sendable {
    static let limit = 300

    private struct Song: Codable, Equatable, Sendable {
        let id: String
        var pick: LyricsPick
    }

    private var songs: [Song] = []

    public init() {}

    /// Setting moves it first, an automatic on-time pick is dropped
    public subscript(id: String) -> LyricsPick {
        get { songs.first { $0.id == id }?.pick ?? LyricsPick() }
        set {
            songs.removeAll { $0.id == id }
            guard newValue != LyricsPick() else { return }
            songs.insert(Song(id: id, pick: newValue), at: 0)
            if songs.count > Self.limit { songs.removeLast(songs.count - Self.limit) }
        }
    }

    /// Puts `newer`'s picks first, a reset to automatic in it not carried over
    package mutating func merge(_ newer: LyricsPicks) {
        for song in newer.songs.reversed() { self[song.id] = song.pick }
    }
}
