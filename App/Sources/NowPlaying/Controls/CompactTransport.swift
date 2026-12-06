import SwiftUI

/// Play beside a song's title, and while skipping next, with previous too while the title still fits whole
struct CompactTransport<Title: View>: View {
    let playSize: CGFloat
    var skipping = true
    @ViewBuilder let title: Title

    /// Counted here, as a skip to a longer title takes previous away before its own haptic plays.
    @State private var skips = 0

    var body: some View {
        HStack(spacing: 12) {
            // Play and next outside, so they keep their state as previous comes and goes
            if skipping {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        title
                        skip(forward: false)
                    }
                    title
                }
            } else {
                title
            }
            PlayPauseButton(size: playSize)
            if skipping {
                skip(forward: true)
            }
        }
        .haptic(.skip, trigger: skips)
    }

    private func skip(forward: Bool) -> some View {
        SkipButton(forward: forward, size: 44, iconSize: 26) { skips += 1 }
    }
}
