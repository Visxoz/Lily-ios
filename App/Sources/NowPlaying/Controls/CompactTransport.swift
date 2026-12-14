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
            // Keep the title in one structural spot so it glides rather than crossfading itself when skipping flips
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    title
                    if skipping {
                        skip(forward: false)
                            .transition(.scale(scale: 0.72).combined(with: .opacity))
                    }
                }
                title
            }
            PlayPauseButton(size: playSize)
            if skipping {
                skip(forward: true)
                    .transition(.scale(scale: 0.72).combined(with: .opacity))
            }
        }
        .haptic(.skip, trigger: skips)
    }

    private func skip(forward: Bool) -> some View {
        SkipButton(forward: forward, size: 44, iconSize: 26) { skips += 1 }
    }
}
