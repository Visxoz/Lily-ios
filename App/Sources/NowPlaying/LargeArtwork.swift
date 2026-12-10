import SwiftUI
import YTMCore

/// Decoded at the player's shared size, which is fetched ahead with the song.
struct LargeArtwork: View {
    static let radius: CGFloat = 8

    let track: Track
    /// With the square clip over it, beside the panel or stood, where the pager's tall one isn't.
    let moves: Bool
    /// The pager's tall clip stands in for it; only the image goes, so the page keeps its place and its action.
    var stillHidden = false

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var shift: CGFloat = 0
    @State private var skips = 0

    var body: some View {
        GeometryReader { space in
            let edge = min(space.size.width, space.size.height)
            let hidden = stillHidden && shift == 0
            // Skip fetching player-size still art while tall motion covers it, keeping RAM hits so fade-out stays smooth
            let artURL: String? = if hidden {
                track.thumbnail.flatMap {
                    ImagePipeline.shared.cachedImage(for: $0, pixelEdge: ImagePipeline.playerEdge) != nil ? $0 : nil
                }
            } else {
                track.thumbnail
            }
            ArtworkView(
                url: artURL, size: edge, radius: Self.radius, pixelEdge: ImagePipeline.playerEdge,
                shadow: (theme.shadowSoft, 16, 8), cachedOnly: stillHidden
            )
                // Shown while dragged, so the swipe has something to follow over the tall clip.
                .opacity(hidden ? 0 : 1)
                .animation(MotionArtworkView.fade, value: stillHidden)
                .overlay {
                    if moves {
                        MotionArtworkView(track: track)
                            .clipShape(RoundedRectangle(cornerRadius: Self.radius))
                    }
                }
                .frame(width: space.size.width, height: space.size.height)
        }
        .offset(x: shift)
        // Hit-tested as a whole, as the still takes no touches while hidden under the tall clip.
        .contentShape(Rectangle())
        .gesture(SidewaysPan(moved: { shift = $0 }, ended: ended))
        .haptic(.skip, trigger: skips)
    }

    private func ended(_ x: CGFloat, velocity: CGFloat) {
        if app.player.skip(swiped: x, velocity: velocity) { skips += 1 }
        withAnimation(Theme.normal) { shift = 0 }
    }
}
