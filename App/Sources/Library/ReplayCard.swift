import SwiftUI
import YTMCore

/// The lyric card's size and type, so neither screen nor Dynamic Type changes what is sent
struct ReplayCard: View {
    private static let art: CGFloat = 56

    let year: Int
    let summary: ReplaySummary
    /// Already in memory, as `ImageRenderer` draws only what it has
    let artwork: CGImage?
    let mesh: [RGB]?

    var body: some View {
        let theme = LyricCard.theme
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Replay")
                    .scaledFont(15, weight: .bold)
                    .foregroundStyle(theme.textSecondary)
                Text(verbatim: String(year))
                    .scaledFont(34, weight: .bold)
                    .foregroundStyle(theme.text)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("\(summary.minutes) minutes listened")
                    .scaledFont(24, weight: .bold)
                    .foregroundStyle(theme.text)
                Text(Formatting.plays(summary.plays))
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.textSecondary)
            }
            if let song = summary.songs.first {
                HStack(spacing: 12) {
                    if let artwork {
                        Image(decorative: artwork, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: Self.art, height: Self.art)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    labelled("Your top song", title: song.title, detail: song.artistNames)
                }
            }
            if let artist = summary.artists.first {
                labelled("Your top artist", title: artist.title, detail: artist.subtitle)
            }
            Spacer(minLength: 0)
            Text(verbatim: "Lily")
                .scaledFont(13, weight: .bold)
                .foregroundStyle(theme.textSecondary)
        }
        .shareCard(mesh: mesh)
    }

    private func labelled(_ label: LocalizedStringResource, title: String, detail: String) -> some View {
        let theme = LyricCard.theme
        return VStack(alignment: .leading, spacing: 2) {
            Text(plain: label)
                .scaledFont(12, weight: .bold)
                .foregroundStyle(theme.textSecondary)
            Text(title)
                .scaledFont(17, weight: .bold)
                .foregroundStyle(theme.text)
            Text(detail)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(theme.textSecondary)
        }
        .lineLimit(1)
    }
}
