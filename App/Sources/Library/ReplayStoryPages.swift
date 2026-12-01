import SwiftUI
import YTMCore

private struct StoryHeading: View {
    let text: Text

    @Environment(\.theme) private var theme

    var body: some View {
        text
            .scaledFont(17, weight: .bold)
            .foregroundStyle(theme.textSecondary)
    }
}

/// A page's big line, shrunk rather than cut
private struct StoryHeadline: View {
    let text: Text

    @Environment(\.theme) private var theme

    var body: some View {
        text
            .scaledFont(40, weight: .bold)
            .foregroundStyle(theme.text)
            .lineLimit(3)
            .minimumScaleFactor(0.5)
    }
}

struct StoryMinutes: View {
    let year: Int
    let minutes: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StoryHeading(text: Text(verbatim: String(year)))
            StoryHeadline(text: Text("\(minutes) minutes listened"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StoryTopSong: View {
    let track: Track
    let plays: Int

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StoryHeading(text: Text("Your top song"))
            // As large as the room left allows, whatever the screen's shape
            GeometryReader { proxy in
                // The player's decode, shared and steady however the room changes
                ArtworkView(url: track.thumbnail, size: min(proxy.size.width, proxy.size.height), radius: Theme.panelRadius, pixelEdge: ImagePipeline.playerEdge)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(track.title)
                    .scaledFont(26, weight: .bold)
                    .foregroundStyle(theme.text)
                    .lineLimit(2)
                Text(track.artistNames)
                    .scaledFont(17, weight: .semibold)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                Text(Formatting.plays(plays))
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(theme.textSecondary)
            }
        }
    }
}

struct StoryTopArtist: View {
    let artist: Card

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            StoryHeading(text: Text("Your top artist"))
            StoryHeadline(text: Text(artist.title))
            Text(artist.subtitle)
                .scaledFont(17, weight: .semibold)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StoryRanked: View {
    private static let art: CGFloat = 56

    let title: LocalizedStringResource
    let cards: [Card]

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StoryHeading(text: Text(plain: title))
            ForEach(cards.indices, id: \.self) { index in
                let card = cards[index]
                HStack(spacing: 14) {
                    Text(verbatim: String(index + 1))
                        .scaledFont(22, weight: .bold)
                        .foregroundStyle(theme.text)
                        .frame(minWidth: 24, alignment: .leading)
                    // Artists keep no art
                    if let thumbnail = card.thumbnail {
                        ArtworkView(url: thumbnail, size: Self.art)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title)
                            .scaledFont(17, weight: .bold)
                            .foregroundStyle(theme.text)
                        Text(card.subtitle)
                            .scaledFont(14, weight: .semibold)
                            .foregroundStyle(theme.textSecondary)
                    }
                    .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The month most listened, over the year's twelve as bars
struct StoryMonths: View {
    private static let chart: CGFloat = 140

    let year: Int
    /// Twelve, January first
    let minutes: [Int]

    @Environment(\.theme) private var theme

    var body: some View {
        // The first of any tie
        let best = minutes.enumerated().max { $0.element < $1.element }
        let most = best?.offset ?? 0
        let peak = CGFloat(max(best?.element ?? 0, 1))
        VStack(alignment: .leading, spacing: 12) {
            StoryHeading(text: Text("Your biggest month"))
            StoryHeadline(text: Text(name(most, .wide)))
            Text("\(best?.element ?? 0) minutes listened")
                .scaledFont(17, weight: .semibold)
                .foregroundStyle(theme.textSecondary)
            HStack(alignment: .bottom, spacing: 6) {
                ForEach(minutes.indices, id: \.self) { month in
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(month == most ? theme.accent : theme.ink.opacity(0.3))
                            .frame(height: max(4, Self.chart * CGFloat(minutes[month]) / peak))
                        Text(name(month, .narrow))
                            .scaledFont(11, weight: .semibold)
                            .foregroundStyle(theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.top, 12)
            // The month and its minutes are read above
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func name(_ month: Int, _ width: Date.FormatStyle.Symbol.Month) -> String {
        Calendar.autoupdatingCurrent.date(from: DateComponents(year: year, month: month + 1))?.formatted(.dateTime.month(width)) ?? ""
    }
}

/// The last page, the card as it is sent and Share beneath
struct StorySummary: View {
    let year: Int
    let summary: ReplaySummary
    let artwork: CGImage?
    let mesh: [RGB]?

    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 20) {
            // Shrunk to fit rather than laid out again, so it shows as sent
            GeometryReader { proxy in
                let size = LyricCard.size
                card
                    .clipShape(RoundedRectangle(cornerRadius: Theme.panelRadius))
                    .scaleEffect(min(proxy.size.width / size.width, proxy.size.height / size.height, 1))
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
            PillButton(title: "Share", primary: true) {
                app.share(card: card, title: String(localized: "Replay \(String(year))"))
            }
        }
    }

    private var card: ReplayCard {
        ReplayCard(year: year, summary: summary, artwork: artwork, mesh: mesh)
    }
}
