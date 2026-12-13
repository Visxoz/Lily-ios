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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shift: CGFloat = 0
    @State private var skips = 0
    @State private var likes = 0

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
                .overlay {
                    IconView(icon: .thumbUpFilled, size: edge * 0.3, colour: .white)
                        .shadow(color: theme.shadowSoft, radius: 12)
                        // Rests on the first phase, hidden; each like runs it through once, fading only under Reduce Motion
                        .phaseAnimator([false, true], trigger: likes) { thumb, shown in
                            thumb.scaleEffect(shown || reduceMotion ? 1 : 0.5).opacity(shown ? 1 : 0)
                        } animation: { shown in
                            shown ? Animation.spring(duration: 0.3, bounce: 0.4) : Animation.easeOut(duration: 0.35).delay(0.15)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        .offset(x: shift)
        // Hit-tested as a whole, as the still takes no touches while hidden under the tall clip.
        .contentShape(Rectangle())
        // A tap fails once the finger moves, so neither the pan nor the sheet's swipe-down waits on it
        .onTapGesture(count: 2, perform: like)
        .gesture(SidewaysPan(moved: { shift = $0 }, ended: ended))
        .haptic(.skip, trigger: skips)
        .haptic(.selection, trigger: likes)
    }

    /// Only ever likes, as a double-tap showing a thumbs-up mustn't take one back
    private func like() {
        guard app.isSignedIn, app.settings.value.ratingButtons else { return }
        if app.rating(of: track) != .like { app.rate(track, .like) }
        likes += 1
    }

    private func ended(_ x: CGFloat, velocity: CGFloat) {
        if app.player.skip(swiped: x, velocity: velocity) { skips += 1 }
        withAnimation(Theme.normal) { shift = 0 }
    }
}
