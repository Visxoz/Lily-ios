import SwiftUI

/// Play beside a song's title, and while skipping next, with previous too while the title still fits whole
struct CompactTransport<Title: View>: View {
    let playSize: CGFloat
    var skipping = true
    @ViewBuilder let title: Title

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    /// Counted here, as a skip to a longer title takes previous away before its own haptic plays.
    @State private var skips = 0

    var body: some View {
        HStack(spacing: 12) {
            // Play and next outside, so they keep their state as previous comes and goes
            if skipping {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        title
                        skip(.previous, "Previous") { app.player.previous() }
                    }
                    title
                }
            } else {
                title
            }
            PlayPauseButton(size: playSize)
            if skipping {
                skip(.next, "Next") { app.player.next() }
            }
        }
        .haptic(.skip, trigger: skips)
    }

    private func skip(_ icon: Icon, _ label: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        IconButton(icon: icon, size: 44, iconSize: 26, colour: theme.text) {
            skips += 1
            action()
        }
        .accessibilityLabel(Text(plain: label))
    }
}
