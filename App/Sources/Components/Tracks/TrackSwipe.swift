import SwiftUI
import YTMCore

extension SwipeAction {
    var icon: Icon? {
        switch self {
        case .none: nil
        case .playNext: .next
        case .addToQueue: .queue
        case .like: .thumbUp
        }
    }
}

/// A side's swipe, a song's from Settings or an episode marking itself listened
private enum Swipe {
    case song(SwipeAction)
    case listened

    var icon: Icon? {
        switch self {
        case .song(let action): action.icon
        case .listened: .check
        }
    }
}

/// The swipes chosen in Settings, VoiceOver uses the menu items instead
struct TrackSwipe: ViewModifier {
    /// How far the finger must carry the row to act
    private static let reach: CGFloat = 72
    /// Clear of the navigation stack's back swipe, which starts at the page's leading edge
    private static let backSwipeEdge: CGFloat = 32

    let track: Track

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    /// The finger's distance across, zero at rest
    @State private var drag: CGFloat = 0
    @State private var swipes = 0

    func body(content: Content) -> some View {
        let chosen = sides
        let left = chosen.left
        let right = chosen.right
        if left == nil, right == nil {
            content
        } else {
            content
                .offset(x: SidewaysPan.resisted(drag, within: Self.reach * 1.5))
                .background {
                    if drag != 0, let icon = (drag < 0 ? left : right)?.icon {
                        // Aligned on the icon so it keeps its side while fading out
                        IconView(icon: icon, size: 22, colour: abs(drag) < Self.reach ? theme.textSecondary : theme.accent)
                            .opacity(min(abs(drag) / Self.reach, 1))
                            .padding(.horizontal, Metrics.rowPadding)
                            .frame(maxWidth: .infinity, alignment: drag < 0 ? .trailing : .leading)
                            .accessibilityHidden(true)
                    }
                }
                .gesture(
                    SidewaysPan(
                        // Clearly sideways only, so a diagonal flick while scrolling queues nothing
                        begins: { velocity, from in
                            abs(velocity.x) > 2 * abs(velocity.y)
                                && (velocity.x < 0 ? left != nil : right != nil && from >= Self.backSwipeEdge)
                        },
                        moved: { x in drag = (x < 0 ? left : right) == nil ? 0 : x },
                        ended: { x, _ in ended(x < 0 ? left : right, past: abs(x) >= Self.reach) }
                    )
                )
                .haptic(.impact, trigger: swipes)
        }
    }

    /// An episode marks itself listened on the first side songs leave free, right then left
    private var sides: (left: Swipe?, right: Swipe?) {
        let (left, right) = (offered(app.swipes.left), offered(app.swipes.right))
        guard track.isEpisode else { return (left, right) }
        return right == nil ? (left, Swipe.listened) : (left ?? Swipe.listened, right)
    }

    /// Like only signed in, as the menu offers it
    private func offered(_ action: SwipeAction) -> Swipe? {
        action == SwipeAction.none || action == .like && !app.isSignedIn ? nil : .song(action)
    }

    private func ended(_ swipe: Swipe?, past: Bool) {
        withAnimation(Theme.normal) { drag = 0 }
        guard past, let swipe else { return }
        switch swipe {
        case .song(SwipeAction.none): return
        case .song(.playNext): app.player.playNext([track])
        case .song(.addToQueue): app.player.addToQueue([track])
        case .song(.like):
            // The same rating again takes it back, which a swipe showing Like mustn't
            guard app.rating(of: track) != .like else { return }
            app.rate(track, .like)
        case .listened:
            // Marks only, as the swipe shows a tick
            guard !app.player.isListened(track) else { return }
            app.player.setListened(track, true)
        }
        swipes += 1
    }
}
