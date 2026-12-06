import SwiftUI
import YTMCore

/// A tick once listened or a bar part way, apart so a mark changing redraws it alone
struct EpisodeMark: View {
    let episode: Track

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        if app.player.isListened(episode) {
            IconView(icon: .check, size: 14, colour: theme.textSecondary)
                .accessibilityLabel("Listened")
        } else if let part = app.player.listenedPart(of: episode) {
            ProgressView(value: part)
                .tint(theme.accent)
                .frame(width: 20)
                .accessibilityLabel("Part listened")
        }
    }
}

/// Kept on the phone, as YouTube's own Mark as played has no known request
struct ListenedItem: View {
    let episode: Track

    @Environment(AppModel.self) private var app

    var body: some View {
        if episode.isEpisode {
            let listened = app.player.isListened(episode)
            Button(listened ? "Mark as not listened" : "Mark as listened") { app.player.setListened(episode, !listened) }
        }
    }
}
