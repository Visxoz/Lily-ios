import SwiftUI
import YTMCore

/// The menu button sits tight against the length, so the title keeps the room.
struct TrackRow: View {
    let track: Track
    let number: Int
    let numbered: Bool
    let play: () -> Void

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let playing = app.isPlaying(track)
        let length = track.duration.map(Formatting.duration)
        Button(action: play) {
            HStack(spacing: Metrics.rowSpacing) {
                Group {
                    if playing {
                        PlayingEqualizer()
                    } else {
                        Text(number, format: .number.grouping(.never))
                            .scaledFont(15)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.45)
                    }
                }
                .frame(width: Metrics.rowNumber)

                if !numbered {
                    ArtworkView(url: track.thumbnail, size: Metrics.rowArt)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .scaledFont(15, weight: .medium)
                        .foregroundStyle(playing ? theme.accent : theme.text)
                    HStack(spacing: 4) {
                        DownloadBadge(videoId: track.id)
                        Text(track.artistNames)
                            .scaledFont(13)
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 0) {
                    // Room for the menu button laid over the row.
                    Color.clear.frame(width: Metrics.rowMore)
                    if let length {
                        Text(length)
                            .monospacedDigit()
                            .scaledFont(14)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(width: Metrics.rowDuration, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, Metrics.rowPadding)
            .frame(height: Metrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .overlay(alignment: .trailing) {
            Menu {
                TrackMenu(track: track)
            } label: {
                IconView(icon: .more, size: 20, colour: theme.textSecondary)
                    .frame(width: Metrics.rowMore, height: Metrics.rowHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More")
            .padding(.trailing, Metrics.rowPadding + (track.duration == nil ? 0 : Metrics.rowDuration))
        }
        .modifier(TrackSwipe(track: track))
        .contextMenu { TrackMenu(track: track) }
    }
}

/// Apart so that play and pause redraw this alone rather than every row.
struct PlayingEqualizer: View {
    var colour: Color?

    @Environment(AppModel.self) private var app
    @Environment(\.offPage) private var offPage

    var body: some View {
        Equalizer(active: app.player.isPlaying && !offPage, colour: colour)
    }
}

struct TrackColumns: View {
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: Metrics.rowSpacing) {
            Text("#")
                .frame(width: Metrics.rowNumber)
            Text("Title")
                .frame(maxWidth: .infinity, alignment: .leading)
            IconView(icon: .clock, size: 16, colour: theme.textSecondary)
                .frame(width: Metrics.rowDuration, alignment: .trailing)
        }
        .scaledFont(14)
        .foregroundStyle(theme.textSecondary)
        .padding(.horizontal, Metrics.rowPadding)
        .frame(height: Metrics.columnsHeight)
        .overlay(alignment: .bottom) {
            theme.divider.frame(height: 1)
        }
        .padding(.bottom, 8)
        .accessibilityHidden(true)
    }
}
