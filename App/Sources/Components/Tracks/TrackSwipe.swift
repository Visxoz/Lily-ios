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

/// A song row's swipes as chosen in Settings, doing what the menu items of those names do, which VoiceOver has
/// instead, attaching nothing while neither does anything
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
        let left = offered(app.swipes.left)
        let right = offered(app.swipes.right)
        if left == SwipeAction.none, right == SwipeAction.none {
            content
        } else {
            content
                .offset(x: SidewaysPan.resisted(drag, within: Self.reach * 1.5))
                .background {
                    if drag != 0, let icon = (drag < 0 ? left : right).icon {
                        // Its side set on the icon, which keeps it as the icon fades out on release
                        IconView(icon: icon, size: 22, colour: abs(drag) < Self.reach ? theme.textSecondary : theme.accent)
                            .opacity(min(abs(drag) / Self.reach, 1))
                            .padding(.horizontal, Metrics.rowPadding)
                            .frame(maxWidth: .infinity, alignment: drag < 0 ? .trailing : .leading)
                            .accessibilityHidden(true)
                    }
                }
                .gesture(
                    SidewaysPan(
                        // Only a clearly sideways drag, so a diagonal flick while scrolling queues nothing
                        begins: { velocity, from in
                            abs(velocity.x) > 2 * abs(velocity.y)
                                && (velocity.x < 0 ? left != SwipeAction.none : right != SwipeAction.none && from >= Self.backSwipeEdge)
                        },
                        moved: { x in drag = (x < 0 ? left : right) == SwipeAction.none ? 0 : x },
                        ended: { x, _ in ended(x < 0 ? left : right, past: abs(x) >= Self.reach) }
                    )
                )
                .haptic(.impact, trigger: swipes)
        }
    }

    /// Like only signed in, as the menu offers it
    private func offered(_ action: SwipeAction) -> SwipeAction {
        action == .like && !app.isSignedIn ? SwipeAction.none : action
    }

    private func ended(_ action: SwipeAction, past: Bool) {
        withAnimation(Theme.normal) { drag = 0 }
        guard past else { return }
        switch action {
        case .none: return
        case .playNext: app.player.playNext([track])
        case .addToQueue: app.player.addToQueue([track])
        case .like:
            // The same rating again takes it back, which a swipe showing Like mustn't
            guard app.rating(of: track) != .like else { return }
            app.rate(track, .like)
        }
        swipes += 1
    }
}
