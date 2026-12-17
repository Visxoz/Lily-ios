import SwiftUI
import YTMCore

/// The playing title is bold rather than in the accent, which the artwork behind Now Playing drowns.
struct QueueRow: View {
    let track: Track
    let current: Bool
    let recommended: Bool
    var cachedOnly = false

    @Environment(\.theme) private var theme

    private static let art: CGFloat = 44

    var body: some View {
        HStack(spacing: 12) {
            ArtworkView(url: track.thumbnail, size: Self.art, cachedOnly: cachedOnly)
                .overlay {
                    if current {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(theme.shadowDeep)
                            .overlay { PlayingEqualizer(colour: theme.onColour) }
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .scaledFont(14, weight: current ? .bold : .medium)
                    .foregroundStyle(theme.text)
                HStack(spacing: 4) {
                    if recommended {
                        IconView(icon: .sparkle, size: 12, colour: theme.textSecondary)
                            .accessibilityLabel("Smart Shuffle pick")
                    }
                    Text(track.artistNames)
                        .scaledFont(13)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(track.duration.map(Formatting.duration) ?? "")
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
