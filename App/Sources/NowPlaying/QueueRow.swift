import SwiftUI
import YTMCore

extension JamEntry {
    var displayTitle: String { title.isEmpty ? String(localized: "Not available") : title }
}

/// The playing title is bold rather than in the accent, which the artwork behind Now Playing drowns.
struct QueueRow: View {
    let title: String
    let artist: String
    let duration: Int?
    let thumbnail: String?
    let current: Bool
    let recommended: Bool
    let cachedOnly: Bool

    init(track: Track, current: Bool, recommended: Bool, cachedOnly: Bool = false) {
        title = track.title
        artist = track.artistNames
        duration = track.duration
        thumbnail = track.thumbnail
        self.current = current
        self.recommended = recommended
        self.cachedOnly = cachedOnly
    }

    init(entry: JamEntry, thumbnail: String?, current: Bool, cachedOnly: Bool = false) {
        title = entry.displayTitle
        artist = entry.artist
        duration = entry.durationS == 0 ? nil : Int(exactly: entry.durationS)
        self.thumbnail = thumbnail
        self.current = current
        recommended = false
        self.cachedOnly = cachedOnly
    }

    @Environment(\.theme) private var theme

    private static let art: CGFloat = 44

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(url: thumbnail, size: Self.art, cachedOnly: cachedOnly)
                .overlay {
                    if current {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(theme.shadowDeep)
                            .overlay { PlayingEqualizer(colour: theme.onColour) }
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .scaledFont(14, weight: current ? .bold : .medium)
                    .foregroundStyle(theme.text)
                HStack(spacing: 4) {
                    if recommended {
                        IconView(icon: .sparkle, size: 12, colour: theme.textSecondary)
                            .accessibilityLabel("Smart Shuffle pick")
                    }
                    Text(verbatim: artist)
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(duration.map(Formatting.duration) ?? "")
                .monospacedDigit()
                .scaledFont(13)
                .foregroundStyle(theme.textSecondary)
        }
        .padding(.horizontal, 8)
        .frame(height: Theme.queueRow)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}
