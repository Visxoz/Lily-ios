import SwiftUI
import YTMCore

/// An artist page's own Replay numbers, worked out once as it opens and gone with none
struct ArtistReplayRows: View {
    private static let top = 5

    let id: String
    let name: String
    /// The page's width inside its padding
    let width: CGFloat

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var found: ReplayArtist?
    @State private var songs: YTMCore.Section?
    /// The lazy stack reruns the task as it scrolls back in, so it's done once per artist
    @State private var done: String?

    var body: some View {
        // Framed, so the task runs while nothing shows yet
        VStack(alignment: .leading, spacing: 0) {
            if let found {
                SectionHeader(title: String(localized: "You and this artist"), more: nil)
                Text(joining: [
                    Text("\(found.minutes) minutes listened").fontWeight(.bold),
                    Text(verbatim: "  •  "),
                    Text(Formatting.plays(found.plays)).foregroundStyle(theme.textSecondary),
                    Text(verbatim: "  •  "),
                    Text("#\(found.rank) of your artists").foregroundStyle(theme.textSecondary),
                ])
                .scaledFont(14)
                .foregroundStyle(theme.text)
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.bottom, 8)
                if let songs {
                    SectionRows(section: songs, width: width)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: id) {
            guard done != id else { return }
            let replay = app.player.replay
            await replay.load()
            let read = await offMain { [stats = replay.stats, id, name, top = Self.top] in stats.artist(id: id, name: name, top: top) }
            if !Task.isCancelled {
                found = read
                songs = read.flatMap { YTMCore.Section.tracks(String(localized: "Your most played"), $0.songs, mode: .section) }
                done = id
            }
        }
    }
}
