import SwiftUI
import YTMPlayback

/// Looks up covers this phone lacks. A guest hearing the music needs them only in the queue, one whose host plays alone
/// needs them wherever the song is shown, so that's done once at the root.
struct JamCovers: ViewModifier {
    let onHost: Bool
    var isShown = true

    @Environment(AppModel.self) private var app
    @Environment(\.isBackgrounded) private var isBackgrounded

    func body(content: Content) -> some View {
        let player = app.player
        let ids: [String] = if let jam = player.jam, jam.status == .connected, isShown, !isBackgrounded, player.playsOnHost == onHost {
            jam.queue.map(\.songID)
        } else {
            []
        }
        content.task(id: ids) {
            guard !ids.isEmpty else { return }
            // Let quick skips settle before looking up the new window
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { await player.loadJamArtwork() }
        }
    }
}
