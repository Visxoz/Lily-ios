import Foundation

/// Artwork and playlist edits change between screens, only the recording matters here
struct LyricsRecording: Hashable, Sendable {
    let id: String
    let title: String
    let artists: [String]
    let duration: Int?
    let isVideo: Bool

    init(_ track: Track) {
        id = track.id
        title = track.title
        artists = track.artists.map(\.name)
        duration = track.duration
        isVideo = track.isVideo
    }
}

/// A picker or a switch back to Automatic can use the same direct answer, before matching or filling words
struct DirectLyrics: Sendable {
    enum Answer: Equatable, Sendable {
        case found(Lyrics)
        case miss
        case failed
    }

    private struct Request: Hashable, Sendable {
        let track: LyricsRecording
        let source: LyricsSource
    }

    private let reads = CachedReads<Request, Answer>(limit: 8, lifetime: .seconds(120))

    func lyrics(
        _ source: LyricsSource, for track: Track,
        fetch: @escaping @Sendable (LyricsSource, Track) async -> Answer = DirectLyrics.asked
    ) async -> Lyrics? {
        guard let length = track.duration, length > 0 else { return nil }
        let key = Request(track: LyricsRecording(track), source: source)
        let answer = try? await reads.value(for: key, keep: Self.fits) {
            await fetch(source, track)
        }
        if case .found(let lyrics) = answer { return lyrics }
        return nil
    }

    /// Caps cached lyrics size so unusually huge replies never stay in RAM
    static func fits(_ lyrics: Lyrics) -> Bool {
        guard !lyrics.lines.isEmpty else { return false }
        var left = 128 << 10
        for lines in [lyrics.lines, lyrics.translations, lyrics.romanised, lyrics.background] {
            for line in lines {
                left -= MemoryLayout<String>.stride + line.utf8.count
                if left < 0 { return false }
            }
        }
        for lines in [lyrics.words, lyrics.backgroundWords] {
            for word in lines.joined() {
                left -= MemoryLayout<Lyrics.Word>.stride + word.text.utf8.count
                if left < 0 { return false }
            }
        }
        return true
    }

    /// Genuine misses are cached briefly so source switches don't re-hit sites, while errors and huge replies never stay
    private static func fits(_ answer: Answer) -> Bool {
        switch answer {
        case .failed: false
        case .miss: true
        case .found(let lyrics): fits(lyrics)
        }
    }

    /// Held to seconds as the lyrics wait on it, LRCLIB and lrc.red longer as they may search after a miss
    private static func asked(_ source: LyricsSource, for track: Track) async -> Answer {
        let result: LyricsSite.TimedResult<Lyrics?> = switch source {
        case .kugou: await LyricsSite.withinResult(.seconds(4)) { try await KuGou.lyrics(for: track) }
        case .lrclib: await LyricsSite.withinResult(.seconds(7)) { try await LRCLIB.lyrics(for: track) }
        case .lrcRed: await LyricsSite.withinResult(.seconds(6)) { try await LrcRed.lyrics(for: track) }
        case .netease: await LyricsSite.withinResult(.seconds(4)) { try await NetEase.lyrics(for: track) }
        case .youtube, .betterLyrics, .spicyLyrics, .qqMusic, .captions: .failed
        }
        return switch result {
        case .answered(let lyrics?): .found(lyrics)
        case .answered(nil): .miss
        case .failed: .failed
        }
    }
}
