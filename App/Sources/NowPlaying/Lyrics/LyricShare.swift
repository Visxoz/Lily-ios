import SwiftUI
import YTMCore

/// How the picked lines go out
enum LyricFormat: CaseIterable {
    /// Lit word by word as sung, for synced lyrics only
    case video, image

    var title: LocalizedStringResource {
        switch self {
        case .video: "Video"
        case .image: "Image"
        }
    }
}

/// What sits behind the lines, all from the artwork
enum LyricStyle: CaseIterable {
    /// Its colours in place, the blurred cover, or its strongest colour flat
    case glow, frost, solid

    var title: LocalizedStringResource {
        switch self {
        case .glow: "Glow"
        case .frost: "Frost"
        case .solid: "Solid"
        }
    }
}

enum LyricShape: CaseIterable {
    case card, story

    var title: LocalizedStringResource {
        switch self {
        case .card: "Card"
        case .story: "Story"
        }
    }

    /// In points, thrice as pixels, 1080 by 1350 or by 1920
    var size: CGSize {
        switch self {
        case .card: LyricCard.size
        case .story: CGSize(width: 360, height: 640)
        }
    }
}

/// Taken as the sheet opens, so a song change underneath leaves it be
struct LyricShare: Identifiable {
    /// The artwork's colours and blur
    nonisolated struct Look: Sendable {
        let accent: RGB
        let mesh: [RGB]
        let frosted: Frosted?
    }

    let track: Track
    /// The run picked, breaks left out, never empty, built once and timed word by word where synced
    let lines: [SungText]
    /// Song seconds the video spans, nil for unsynced lyrics, which go out as an image only
    let clip: Range<Double>?
    /// Already in memory, as `ImageRenderer` draws only what it has
    let artwork: CGImage?
    let look: Look?

    var id: String { track.id }

    /// The share sheet's title
    var title: String { [track.title, track.artistNames].filter { !$0.isEmpty }.joined(separator: "  •  ") }

    @concurrent fileprivate static func look(of image: CGImage) async -> Look {
        let (accent, mesh) = ArtworkPalette.colours(image)
        return Look(accent: accent, mesh: mesh, frosted: ArtworkColours.frost(image))
    }
}

extension AppModel {
    /// Opens once the small artwork and its colours are in hand
    func shareLyrics(_ lyrics: Lyrics, run: ClosedRange<Int>) async {
        guard let track = player.current else { return }
        let synced = lyrics.isSynced
        let lines = lyrics.pickable.filter(run.contains).map { i in
            SungText(lyrics.lines[i], words: synced ? lyrics.timedWords(i) : [])
        }
        guard !lines.isEmpty else { return }
        let image = await LyricCard.artwork(track.thumbnail)
        let look = if let image { await LyricShare.look(of: image) } else { LyricShare.Look?.none }
        guard sheet == .nowPlaying, player.current?.id == track.id else { return }
        lyricShare = LyricShare(track: track, lines: lines, clip: lyrics.clip(run), artwork: image, look: look)
    }
}
