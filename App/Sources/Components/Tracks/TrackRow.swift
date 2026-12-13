import SwiftUI
import YTMCore

/// The menu button sits tight against the length, so the title keeps the room.
struct TrackRow: View {
    let track: Track
    let number: Int
    let numbered: Bool
    let play: () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.trackSelection) private var selection

    var body: some View {
        if let selection, selection.isActive {
            // A tap picks the song, with no menu, swipes or drag to act on it alone
            let picked = selection.contains(track)
            button(picked: picked) { selection.toggle(track) }
                .background { if picked { RoundedRectangle(cornerRadius: 6).fill(theme.hover) } }
                .accessibilityAddTraits(picked ? .isSelected : [])
        } else {
            row
        }
    }

    private func button(picked: Bool? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TrackRowLabel(track: track, number: number, numbered: numbered, picked: picked)
                .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
    }

    private var row: some View {
        button(action: play)
            .overlay(alignment: .trailing) {
                Menu {
                    TrackMenu(track: track)
                } label: {
                    IconView(icon: .more, size: 20, colour: theme.textSecondary)
                        .frame(width: Metrics.rowMore, height: Metrics.rowHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More options")
                .padding(.trailing, Metrics.rowPadding + (track.duration == nil ? 0 : Metrics.rowDuration))
            }
            .modifier(TrackSwipe(track: track))
            .contextMenu { TrackMenu(track: track) }
    }
}

/// A song row's look, without its button, menu or swipes
struct TrackRowLabel: View {
    let track: Track
    let number: Int
    let numbered: Bool
    /// A song not yet found, as on import
    var dimmed = false
    /// In place of the length
    var note: String?
    /// Picked or not, nil when not picking
    var picked: Bool?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let playing = app.isPlaying(track)
        HStack(spacing: Metrics.rowSpacing) {
            Group {
                if let picked {
                    PickMark(picked: picked)
                } else if playing {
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
                    .foregroundStyle(playing ? theme.accent : dimmed ? theme.textDim : theme.text)
                HStack(spacing: 4) {
                    DownloadBadge(videoId: track.id)
                    LikedMark(track: track)
                    if track.isEpisode { EpisodeMark(episode: track) }
                    Text(track.byline)
                        .scaledFont(13)
                        .foregroundStyle(dimmed ? theme.textDim : theme.textSecondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 0) {
                // Room for the overlaid menu button
                Color.clear.frame(width: Metrics.rowMore)
                if let note {
                    Text(note)
                        .scaledFont(13)
                        .foregroundStyle(theme.textDim)
                        .lineLimit(1)
                } else if let length = track.duration.map(Formatting.duration) {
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
    }
}

/// Apart so a rating redraws this alone rather than every row.
private struct LikedMark: View {
    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        if app.isSignedIn, app.rating(of: track) == .like {
            IconView(icon: .thumbUpFilled, size: 14, colour: theme.accent)
                .accessibilityLabel("Liked")
        }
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
            Text(verbatim: "#")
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
